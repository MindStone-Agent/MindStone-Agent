#!/usr/bin/env bash
# install-stack.sh and per-agent sandboxes (#396, S5b1; plan v2.2 2.20, 2.23 and 2.24, v1.2 2.12.1), with docker, curl,
# git, uname, stat, getent and the service managers stubbed (the project folder's stand-ins are smoke-project-folder.sh's).
# Nothing starts a container. The stub docker answers each engine from a fixture, keeps volumes as folders, images as
# files and containers and networks as lines of a list, and records every call; its `docker run` of G11's checker runs
# the real scripts/agent-sandbox-compose-rules.mjs with this machine's node on what it is given.
#   (IN2) .env in per-agent mode: the mode, the install id (32 hex), the engine's socket and its group, the guard's group
#         (10403), the sandbox image, COMPOSE_FILE and the engine verdict; a re-run keeps them; --no-agent-sandboxes
#         (C6) removes the mode, COMPOSE_FILE and the verdict and keeps the install id and both groups
#   (IN3) each engine, both ways: --agent-sandboxes on an existing shared install refuses with the engine's own reason
#         (exit non-zero, .env byte-equal, nothing built), and a fresh default falls back to the shared sandbox saying
#         why; never in the project folder's words. The accepted edges (each floor, API 1.47 at both ends, seccomp
#         "default") set per-agent sandboxes up. A per-agent install whose engine became one of them refuses its re-run.
#         WSL (WSL_DISTRO_NAME) on an engine that would otherwise pass is refused as untested, its class wsl2.
#   (C1)  a non-local endpoint (DOCKER_HOST tcp:// and ssh://, a context elsewhere, a context at another socket), both ways
#   (IN4) the socket and its group come from stat of the endpoint's own socket
#   (IN5) every compose call: compose.yml, the overlay, compose.project.yml, compose.project-caseless.yml, in that
#         order; the overlay only in per-agent mode; COMPOSE_FILE the same list; in shared mode (--no-agent-sandboxes)
#         with a compose.override.yml, compose.yml then the override, and no overlay
#   (IN6) --uninstall: the labeled sweep first (the manager and the guard stopped, this install's containers and
#         networks removed, another install's left), the project folder untouched; the same for --no-agent-sandboxes
#         (whose sweep runs before .env or the overlay changes) and for a shared run that has an install id; an install
#         id that isn't 32 hex, and a re-list that fails, fail the sweep
#   (IN7) after the build the guard and the manager are force-recreated; the sandbox image is built with the
#         shared-sandbox profile; turning per-agent on for an existing install removes the shared sandbox
#   (IN8) --project-agent: the id rule, stored, default "default", refused with --no-project, without a project, in
#         shared mode and with --uninstall; the default agent's alias is kept as default, with its log line (A1)
#   (C2)  G11's checker, fed by the real docker compose config (STUB_REAL_CONFIG; without it these rows fail, unless
#         SMOKE_ALLOW_NO_COMPOSE=1 skips them, counted):
#         gateway.env's and console.env's values never reach its stdin; an interpolated .env value reaches only its
#         stdin (never its output, the installer's output, or a file in the install folder or TMPDIR); its docker run is
#         exactly the ruled argv
#   (OVR) per-agent sandboxes don't use compose.override.yml: a per-agent run with one there (a file or a link) that
#         asks for them (the stored key, the updater's run, --agent-sandboxes) is refused with the exact text, rc
#         non-zero, .env byte for byte, nothing built, and no compose call reads the override; a fresh install's default
#         falls back to the shared sandbox with the exact warning, keeping the override; --no-agent-sandboxes and a
#         shared re-run use it as before
#   (G11) a .env value that binds the engine's data (MINDSTONE_MONGO_DATA) refuses before the stack's build and up,
#         naming the rule, the service and the path; the stack is read twice, with and without compose.override.yml
#         (the same files, since a per-agent run has none); a checker with no answer, or one that exits non-zero, fails
#         closed, naming only its exit code; only in per-agent mode. (G11ORDER) the gateway's build from the stack's own
#         files, G11's reads and checker, and only then the stack's build and up; every read before G11 (and before the
#         override's refusal) without compose.override.yml
#   (G5)  the guard socket's folder owned by another uid, or with another mode, or unreadable, fails the run and stops
#         the guard and the manager; 65534 with 0711 or 0750 passes
#   (D4)  option (b): a change of any approval key stops the manager and the guard, disconnects the gateway and egress
#         from the old project sandbox's network, removes the sandbox then its network, then up; a "none" sandbox and
#         another install's stay; no change, no removal; a reset that fails is finished by the next plain run
#   (C3)  the printed Manage commands (and --uninstall's "Start it again"), run as printed with `config --format json`
#         through the real docker compose (failing without it, unless SMOKE_ALLOW_NO_COMPOSE=1); the per-agent summary's
#         Customise lines say compose.override.yml isn't used (and the shared summary's don't); one added later isn't
#         read by the printed Start command, and the installer's next run refuses it
#   (C4)  a fresh per-agent run stopped after its decision is recorded runs per-agent again; a fresh
#         --no-agent-sandboxes run that stops records shared and stays shared; a fallback records nothing and clears an
#         earlier record; an unknown fresh state is shared, saying why, and records shared with the flag; the record goes
#         once an install completes. (IN6, S2-3) --no-agent-sandboxes whose build then fails says the sweep is done
#   (C5)  the engine verdict in both modes; --no-agent-sandboxes removes it and the next run writes it again
#   (E)   the stack's variables exported in the shell never reach docker compose
#   (UP3) the notice: what changes, the engine, Users with agents, shell tools and Users' agents; no --users-sandbox
#   (D6)  the bash copy of the version floor equals sandbox/control/guard.mjs's MIN_VERSIONS
#   (UPD) the installer run as the host updater runs it keeps per-agent mode; the updater's backup copies the overlay
# The engine's socket must exist here (/var/run/docker.sock or /run/docker.sock: the installer tests it with -S); its
# group is stat's stand-in answer. C2 and C3 need the real docker compose (no daemon): without it their rows fail, or,
# with SMOKE_ALLOW_NO_COMPOSE=1, are printed as skipped and counted. INSTALLER and UPDATER run other copies (the mutation check does). The folders are under
# SMOKE_PROJECT_PARENT (default: your home folder), removed at the end. Ports: base+176 and base+177 (only checked free).
# Exit 0: passed. Exit 2: SKIP (a port in use, no socket, no node). Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
UPDATER="${UPDATER:-${ROOT}/deploy/updater/mindstone-updater.sh}"
RULES="${ROOT}/scripts/agent-sandbox-compose-rules.mjs"
REAL_HOME="${HOME}"
REAL_GIT="$(command -v git)"
PATH="$(printf '%s' "${PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)"
ORIG_PATH="${PATH}"
REAL_DOCKER="$(command -v docker 2>/dev/null || true)"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-install.XXXXXX")" && pwd -P)"
PARENT="$(cd -P "$(mktemp -d "${SMOKE_PROJECT_PARENT:-${REAL_HOME}}/mindstone-agent-install-smoke.XXXXXX")" && pwd -P)"
completed=""
cleanup() {
  local status=$?
  chmod -R u+rwx "${PARENT}" "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}" "${PARENT}"
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
cd "${ROOT}"

FAILED=0; PASSED=0; SKIPPED=0
# check ROW NAME CONDITION: the condition is eval'd here.
# DIAG, when set by the row, is printed under a failure (indented), so a run names its cause.
check() {
  if eval "$3"; then echo "ok $1 $2"; PASSED=$((PASSED + 1)); return 0; fi
  echo "FAIL $1 $2"
  FAILED=$((FAILED + 1))
  if [[ -n "${DIAG:-}" ]]; then printf '%s\n' "${DIAG}" | head -n 30 | sed 's/^/    | /'; fi
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then printf '%s\n' "${out:-}" | tail -n 8; fi
}
skip() { echo "skip $1 $2 ($3)"; SKIPPED=$((SKIPPED + 1)); }
# no_compose ROW NAME: a ruled row that needs the real docker compose, which isn't here: it fails, unless
# SMOKE_ALLOW_NO_COMPOSE=1 says to skip it (counted).
no_compose() {
  if [[ -n "${SMOKE_ALLOW_NO_COMPOSE:-}" ]]; then skip "$1" "$2" "no real docker compose on PATH; SMOKE_ALLOW_NO_COMPOSE=1"; return 0; fi
  echo "FAIL $1 $2 (no real docker compose: $1's ruled row can't run)"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 176)); GPORT=$((BASE + 177))
for port in "${CPORT}" "${GPORT}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done
command -v node >/dev/null 2>&1 || { echo "SKIP: node isn't on PATH (G11's checker, scripts/agent-sandbox-compose-rules.mjs, runs with it); nothing was checked." >&2; completed=1; exit 2; }
# The engine's socket: the installer accepts unix:///var/run/docker.sock or unix:///run/docker.sock and tests it with -S.
SOCK=""; ALT_SOCK=""
for s in /var/run/docker.sock /run/docker.sock; do
  [[ -S "${s}" ]] || continue
  if [[ -z "${SOCK}" ]]; then SOCK="${s}"; else ALT_SOCK="${s}"; fi
done
[[ -n "${SOCK}" ]] || { echo "SKIP: neither /var/run/docker.sock nor /run/docker.sock is a socket here, so no engine can be accepted; nothing was checked." >&2; completed=1; exit 2; }
REAL_COMPOSE=""
if [[ -n "${REAL_DOCKER}" ]] && "${REAL_DOCKER}" compose version --short >/dev/null 2>&1; then REAL_COMPOSE=1; fi

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
file_sha() { if [[ -f "$1" ]]; then sha <"$1"; else echo none; fi; }
tree_hash() {
  (cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r f; do
    if [[ -L "${f}" ]]; then printf 'L %s %s\n' "${f}" "$(readlink "${f}")"
    elif [[ -d "${f}" ]]; then printf 'D %s %s\n' "${f}" "$(ls -ld "${f}" | cut -c1-10)"
    else printf 'F %s %s %s\n' "${f}" "$(ls -ld "${f}" | cut -c1-10)" "$(sha <"${f}")"; fi
  done) | sha
}
value() { [[ -f "$1/.env" ]] || return 0; awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "$1/.env"; }
has_key() { [[ -f "$1/.env" ]] && grep -q "^$2=" "$1/.env"; }
# env_put DIR KEY VALUE / env_del DIR KEY: .env edited by hand.
env_put() { [[ -d "$1" ]] || return 0; env_del "$1" "$2"; printf '%s=%s\n' "$2" "$3" >>"$1/.env"; }
env_del() { [[ -f "$1/.env" ]] || return 0; awk -F= -v k="$2" '$1 != k' "$1/.env" >"$1/.env.edit" && cat "$1/.env.edit" >"$1/.env" && rm -f "$1/.env.edit"; }

# --- Stand-ins ---------------------------------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; ACCT="${TMP_DIR}/acct"; STATE="${TMP_DIR}/state"; CAPTURE="${TMP_DIR}/capture"
ITMP="${TMP_DIR}/installer-tmp"
mkdir -p "${STUB}" "${ACCT}" "${STATE}/volumes" "${STATE}/images" "${CAPTURE}" "${ITMP}"
VOLROOT="${STATE}/volumes"; IMAGES="${STATE}/images"; OBJS="${STATE}/objects"; : >"${OBJS}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
ENGINES="${TMP_DIR}/engines"; mkdir -p "${ENGINES}"
FAKE_OWNERS="${TMP_DIR}/owners"; : >"${FAKE_OWNERS}"
FAKE_FS="${TMP_DIR}/file-systems"; : >"${FAKE_FS}"
FAKE_ATTRS="${TMP_DIR}/attributes"; : >"${FAKE_ATTRS}"
FAKE_GIDS="${TMP_DIR}/socket-groups"
ACCOUNTS="${TMP_DIR}/accounts"
STACKANS="${TMP_DIR}/stack-answer"
REAL_DOCKER_HOME="${REAL_HOME}"
export CALLS ENGINES FAKE_OWNERS FAKE_FS FAKE_ATTRS FAKE_GIDS ACCOUNTS REAL_GIT VOLROOT IMAGES OBJS STATE CAPTURE STACKANS RULES REAL_DOCKER REAL_DOCKER_HOME
# The engine's socket group, as stat answers it, per socket path.
printf '/var/run/docker.sock\t4242\n/run/docker.sock\t4343\n' >"${FAKE_GIDS}"
gid_of() { awk -F'\t' -v p="$1" '$1 == p { print $2; exit }' "${FAKE_GIDS}"; }
# What the gateway's volume says to the notice's and --project-agent's read (AGENT_STACK_JS).
printf 'ALIAS=main\nSHELL=on\nUSERS_AGENTS=on\nUSERS_WITH_AGENTS=3\n' >"${STACKANS}"

# Engines: what `docker info --format` answers (OSType|Kernel|Name|OperatingSystem|ServerVersion|MemoryLimit|PidsLimit|
# CpuCfsQuota|SwapLimit|SecurityOptions|Labels; the project folder's 6-field read gets fields 1-4, 10, 11), the endpoint
# `docker context inspect` answers, this host's `uname -s -r -n`, and `docker version`'s APIVersion|MinAPIVersion.
engine() { # engine NAME INFO ENDPOINT "S R N" [API]
  printf '%s\n' "$2" >"${ENGINES}/$1.info"; printf '%s\n' "$3" >"${ENGINES}/$1.endpoint"
  printf '%s\n' $4 >"${ENGINES}/$1.uname"; printf '%s\n' "${5:-1.47|1.24}" >"${ENGINES}/$1.api"
}
HOSTK=6.8.0-49-generic; HOSTN=linuxhost
LINUX="Linux ${HOSTK} ${HOSTN}"; MAC="Darwin 25.6.0 devmac"
SEC_OK='["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]'
native_info() { printf 'linux|%s|%s|Ubuntu 24.04.1 LTS|%s|%s|%s|%s|%s|%s|[]' "${HOSTK}" "${HOSTN}" "$1" "$2" "$3" "$4" "$5" "$6"; }
NATIVE="$(native_info 27.3.1 true true true true "${SEC_OK}")"
NATIVE_EP="unix://${SOCK}"
engine native "${NATIVE}" "${NATIVE_EP}" "${LINUX}"
[[ -z "${ALT_SOCK}" ]] || engine native-alt "${NATIVE}" "unix://${ALT_SOCK}" "${LINUX}"
engine desktop-mac 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|27.3.1|true|true|true|true|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///Users/dev/Library/Containers/com.docker.docker/Data/docker-cli.sock"]' unix:///Users/dev/.docker/run/docker.sock "${MAC}"
engine desktop-linux 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|27.3.1|true|true|true|true|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock"]' unix:///home/dev/.docker/desktop/docker.sock "${LINUX}"
engine orbstack 'linux|6.12.10-orbstack-00297-gf8f6e015b993|orbstack|OrbStack|27.3.1|true|true|true|true|["name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.orbstack/run/docker.sock "${MAC}"
engine rancher 'linux|6.6.14-0-virt|lima-rancher-desktop|Alpine Linux v3.19|26.1.5|true|true|true|true|["name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.rd/docker.sock "${MAC}"
engine lima 'linux|6.8.0-50-generic|lima-default|Ubuntu 24.04.1 LTS|27.3.1|true|true|true|true|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.lima/default/sock/docker.sock "${MAC}"
engine colima-mac 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|27.3.1|true|true|true|true|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.colima/default/docker.sock "${MAC}"
# colima with a named profile (D1): its own VM name and socket folder.
engine colima-profile 'linux|6.8.0-50-generic|colima-work|Ubuntu 24.04.1 LTS|27.3.1|true|true|true|true|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.colima/work/docker.sock "${MAC}"
engine colima-linux 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|27.3.1|true|true|true|true|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///home/dev/.colima/default/docker.sock "${LINUX}"
# A VM that looks native but for its kernel, reached at the engine's own socket path: only the class refuses it.
engine vm-kernel "linux|6.8.0-50-generic|${HOSTN}|Ubuntu 24.04.1 LTS|27.3.1|true|true|true|true|${SEC_OK}|[]" "${NATIVE_EP}" "${LINUX}"
engine rootless "$(native_info 27.3.1 true true true true '["name=seccomp,profile=builtin","name=rootless","name=cgroupns"]')" unix:///run/user/1500/docker.sock "${LINUX}"
engine userns "$(native_info 27.3.1 true true true true '["name=apparmor","name=seccomp,profile=builtin","name=userns"]')" "${NATIVE_EP}" "${LINUX}"
engine windows 'windows|10.0 26100 (26100.1.amd64fre.ge_release.240331-1435)|docker-desktop|Docker Desktop|27.3.1|true|true|true|true|["name=seccomp,profile=unconfined"]|[]' npipe:////./pipe/docker_engine "${MAC}"
engine unreadable UNREADABLE "${NATIVE_EP}" "${LINUX}"
engine no-endpoint "${NATIVE}" UNREADABLE "${LINUX}"
engine remote-context "${NATIVE}" tcp://10.0.0.5:2376 "${LINUX}"
engine other-socket "${NATIVE}" unix:///home/dev/other.sock "${LINUX}"
engine v25-old "$(native_info 25.0.4 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine v25-floor "$(native_info 25.0.5 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine v24 "$(native_info 24.0.9 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine v23-old "$(native_info 23.0.10 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine v23-floor "$(native_info 23.0.11 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine v20 "$(native_info 20.10.24 true true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine api-low "${NATIVE}" "${NATIVE_EP}" "${LINUX}" '1.46|1.24'
engine api-high "${NATIVE}" "${NATIVE_EP}" "${LINUX}" '1.49|1.48'
engine api-edge "${NATIVE}" "${NATIVE_EP}" "${LINUX}" '1.47|1.47'
engine no-memory "$(native_info 27.3.1 false true true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine no-pids "$(native_info 27.3.1 true false true true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine no-cpu "$(native_info 27.3.1 true true false true "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine no-swap "$(native_info 27.3.1 true true true false "${SEC_OK}")" "${NATIVE_EP}" "${LINUX}"
engine no-seccomp "$(native_info 27.3.1 true true true true '["name=apparmor","name=cgroupns"]')" "${NATIVE_EP}" "${LINUX}"
engine seccomp-unconfined "$(native_info 27.3.1 true true true true '["name=apparmor","name=seccomp,profile=unconfined","name=cgroupns"]')" "${NATIVE_EP}" "${LINUX}"
engine seccomp-default "$(native_info 27.3.1 true true true true '["name=apparmor","name=seccomp,profile=default","name=cgroupns"]')" "${NATIVE_EP}" "${LINUX}"

cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
# install-stack.sh's docker (see the smoke's header). Every call goes to CALLS; a compose call with the names of the
# stack's variables its environment has (none, when dc unset them all).
e="${ENGINES}/${STUB_ENGINE:-native}"
env_value() { [[ -f "$1" ]] || return 0; awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1"; }
if [[ "${1:-}" == compose ]]; then
  set_names=""
  for n in $(compgen -e); do
    case "${n}" in
      MINDSTONE_SANDBOX_MEMORY | MINDSTONE_SANDBOX_CPUS | MINDSTONE_SANDBOX_PIDS | MINDSTONE_SANDBOX_WORKSPACE_SIZE | MINDSTONE_EGRESS_UPSTREAM | \
        MINDSTONE_EGRESS_UPSTREAM_NAMES | MINDSTONE_AGENT_SANDBOXES | MINDSTONE_INSTALL_ID | MINDSTONE_DOCKER_SOCKET | MINDSTONE_DOCKER_SOCKET_GID | \
        MINDSTONE_GUARD_SOCKET_GID | MINDSTONE_SANDBOX_IMAGE | MINDSTONE_SANDBOX_MAX_RUNNING | MINDSTONE_SANDBOX_RUNTIME | \
        MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4 | MINDSTONE_PROJECT_AGENT | MINDSTONE_ENGINE_*) set_names+=" ${n}" ;;
    esac
  done
  echo "docker $* | shell:${set_names}" >>"${CALLS}"
  # STUB_REAL_CONFIG=1: G11's two reads of the stack (every profile on, ollama's among them) go to the real docker
  # compose (no daemon: config only reads the files), so the installer's own pipe carries what compose really prints.
  # Each is noted in CAPTURE/real-compose.
  if [[ -n "${STUB_REAL_CONFIG:-}" && -n "${REAL_DOCKER:-}" && " $* " == *" --profile ollama "* && " $* " == *" config --format json"* ]]; then
    echo "$*" >>"${CAPTURE}/real-compose"
    HOME="${REAL_DOCKER_HOME}" exec "${REAL_DOCKER}" "$@"
  fi
else
  echo "docker $*" >>"${CALLS}"
fi
img() { printf '%s/%s' "${IMAGES}" "$(printf '%s' "$1" | tr '/:' '__')"; }

# Containers and networks: OBJS, one a line, "KIND ID STATE LABELS" (LABELS k=v,k=v).
label_of() { local kv IFS=,; for kv in $1; do [[ "${kv%%=*}" != "$2" ]] || { printf '%s' "${kv#*=}"; return 0; }; done; }
holds() { # LABELS FILTER...: each label=K or label=K=V filter holds
  local labels=",$1," f; shift
  for f in "$@"; do
    f="${f#label=}"
    if [[ "${f}" == *=* ]]; then [[ "${labels}" == *",${f},"* ]] || return 1
    else [[ "${labels}" == *",${f}="* ]] || return 1; fi
  done
}
render() { # FORMAT ID LABELS: {{.ID}} and {{.Label "K"}}; any other field is empty
  local fmt="$1" out="" tok o='{{' c='}}'
  while [[ "${fmt}" == *"${o}"*"${c}"* ]]; do
    out+="${fmt%%"${o}"*}"; fmt="${fmt#*"${o}"}"
    tok="${fmt%%"${c}"*}"; fmt="${fmt#*"${c}"}"
    case "${tok}" in
      .ID) out+="$2" ;;
      .Label*) out+="$(label_of "$3" "$(printf '%s' "${tok}" | sed 's/^\.Label "\(.*\)"$/\1/')")" ;;
    esac
  done
  printf '%s\n' "${out}${fmt}"
}
objects() { # KIND ALL FORMAT FILTER...
  local kind="$1" all="$2" fmt="$3" k id state labels; shift 3
  while read -r k id state labels; do
    [[ "${k}" == "${kind}" ]] || continue
    [[ "${all}" == 1 || "${state}" == running ]] || continue
    holds "${labels}" "$@" || continue
    if [[ -n "${fmt}" ]]; then render "${fmt}" "${id}" "${labels}"; else printf '%s\n' "${id}"; fi
  done <"${OBJS}"
}
forget() { awk -v k="$1" -v i="$2" '!($1 == k && $2 == i)' "${OBJS}" >"${OBJS}.new" && mv -f "${OBJS}.new" "${OBJS}"; }
parse() { ALL=0; FMT=""; FILTERS=(); while [[ $# -gt 0 ]]; do case "$1" in -a | -aq | -qa) ALL=1 ;; --filter) FILTERS+=("$2"); shift ;; --format) FMT="$2"; shift ;; esac; shift; done; }

# The resolved config `docker compose config --format json` prints for DIR (two spaces a level, as Compose prints it):
# the overlay's services when it is among the files, egress with .env's MINDSTONE_EGRESS_UPSTREAM (which compose.yml
# interpolates), gateway.env's and console.env's values only when env files are resolved, a console that binds the
# Docker socket when compose.override.yml says so, and mongodb's bind of .env's MINDSTONE_MONGO_DATA when .env has one
# (compose.yml interpolates it into the data bind, with or without compose.override.yml).
jesc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "${s}"; }
envobj() {
  local line sep="" out="{"
  if [[ -f "$1" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      out+="${sep}\"${BASH_REMATCH[1]}\": \"$(jesc "${BASH_REMATCH[2]}")\""; sep=", "
    done <"$1"
  fi
  printf '%s}' "${out}"
}
config_json() { # DIR PROJECT RESOLVE OVERLAY OVERRIDE
  local dir="$1" p="$2" envg="{}" envc="{}" volc="" sock up
  if [[ "$3" == 1 ]]; then envg="$(envobj "${dir}/gateway.env")"; envc="$(envobj "${dir}/console.env")"; fi
  if [[ "$5" == 1 ]] && grep -q '/var/run/docker.sock' "${dir}/compose.override.yml"; then
    volc='{"type": "bind", "source": "/var/run/docker.sock", "target": "/var/run/docker.sock"}'
  fi
  local mongo
  mongo="$(env_value "${dir}/.env" MINDSTONE_MONGO_DATA)"
  sock="$(env_value "${dir}/.env" MINDSTONE_DOCKER_SOCKET)"; sock="${sock:-/var/run/docker.sock}"
  up="$(env_value "${dir}/.env" MINDSTONE_EGRESS_UPSTREAM)"
  printf '{\n  "name": "%s",\n  "services": {\n' "$(jesc "${p}")"
  [[ -z "${mongo}" ]] || printf '    "mongodb": {\n      "volumes": [{"type": "bind", "source": "%s", "target": "/data/db"}]\n    },\n' "$(jesc "${mongo}")"
  printf '    "console": {\n      "environment": %s,\n      "volumes": [%s]\n    },\n' "${envc}" "${volc}"
  printf '    "egress": {\n      "environment": {"MINDSTONE_EGRESS_UPSTREAM": "%s"}\n    },\n' "$(jesc "${up}")"
  printf '    "gateway": {\n      "environment": %s\n    }' "${envg}"
  if [[ "$4" == 1 ]]; then
    printf ',\n    "sandbox-guard": {\n      "volumes": [{"type": "bind", "source": "%s", "target": "/var/run/docker.sock"}, {"type": "volume", "source": "guard-socket", "target": "/run/mindstone-guard"}]\n    },\n' "$(jesc "${sock}")"
    printf '    "sandbox-manager": {\n      "volumes": [{"type": "volume", "source": "guard-socket", "target": "/run/mindstone-guard", "read_only": true}]\n    }'
  fi
  printf '\n  },\n  "volumes": {\n    "gateway-runtime": {"name": "%s_gateway-runtime"}' "$(jesc "${p}")"
  [[ "$4" != 1 ]] || printf ',\n    "guard-socket": {"name": "%s_guard-socket"}' "$(jesc "${p}")"
  printf '\n  }\n}\n'
}

case "${1:-} ${2:-}" in
  "info --format")
    info="$(cat "${e}.info")"; [[ "${info}" != UNREADABLE ]] || exit 1
    if [[ "$3" == *ServerVersion* ]]; then printf '%s\n' "${info}"; else printf '%s\n' "${info}" | awk -F'|' -v OFS='|' '{ print $1, $2, $3, $4, $10, $11 }'; fi
    exit 0 ;;
  "version --format") cat "${e}.api"; exit 0 ;;
  "context inspect") ep="$(cat "${e}.endpoint")"; [[ "${ep}" != UNREADABLE ]] || exit 1; printf '%s\n' "${ep}"; exit 0 ;;
  "volume inspect") [[ -d "${VOLROOT}/$3" ]]; exit $? ;;
  "image inspect")
    if [[ "$3" == -f ]]; then n="$5"; else n="$3"; fi
    if [[ -f "$(img "${n}")" ]]; then [[ "$3" != -f ]] || cat "$(img "${n}")"; exit 0; fi
    echo "Error response from daemon: No such image: ${n}" >&2; exit 1 ;;
  "image rm") rm -f "$(img "$3")"; exit 0 ;;
  "network ls") shift 2; parse "$@"; objects network 1 "" ${FILTERS[@]+"${FILTERS[@]}"}; exit 0 ;;
  "network rm") shift 2; for id in "$@"; do forget network "${id}"; done; exit 0 ;;
  "network disconnect") exit 0 ;;
esac
case "${1:-}" in
  info) exit 0 ;;
  tag) printf '%s' "$2" >"$(img "$3")"; exit 0 ;;
  ps)
    # STUB_RELIST_FAIL=1: the second listing of this install's labeled containers (the sweep's re-list) fails.
    if [[ -n "${STUB_RELIST_FAIL:-}" && " $* " == *" label=com.mindstone.install="* ]]; then
      n=$(( $(cat "${CAPTURE}/relist" 2>/dev/null || echo 0) + 1 )); echo "${n}" >"${CAPTURE}/relist"
      [[ "${n}" -lt 2 ]] || exit 1
    fi
    shift; parse "$@"; objects container "${ALL}" "${FMT}" ${FILTERS[@]+"${FILTERS[@]}"}; exit 0 ;;
  stop) shift; for id in "$@"; do awk -v i="${id}" '$1 == "container" && $2 == i { $3 = "exited" } { print }' "${OBJS}" >"${OBJS}.new" && mv -f "${OBJS}.new" "${OBJS}"; done; exit 0 ;;
  rm)
    shift; [[ "${1:-}" != -f ]] || shift
    # STUB_WATCH_DIR: what that install folder holds as the sweep removes this install's containers.
    if [[ -n "${STUB_WATCH_DIR:-}" ]]; then
      echo "rm-state: overlay=$([[ -f "${STUB_WATCH_DIR}/compose.agent-sandboxes.yml" ]] && echo yes || echo no) key=$(env_value "${STUB_WATCH_DIR}/.env" MINDSTONE_AGENT_SANDBOXES)" >>"${CALLS}"
    fi
    # STUB_RM_FAIL=ID: docker rm of that container fails, and it stays.
    for id in "$@"; do
      if [[ -n "${STUB_RM_FAIL:-}" && "${id}" == "${STUB_RM_FAIL}" ]]; then echo "Error response from daemon: stub: ${id} can't be removed" >&2; exit 1; fi
      forget container "${id}"
    done; exit 0 ;;
  run)
    # G11's checker: its arguments and stdin kept; the real rules module, or STUB_G11's answer.
    if [[ " $* " == *" scripts/agent-sandbox-compose-rules.mjs "* ]]; then
      printf '%s\n' "$@" >"${CAPTURE}/g11.argv"
      cat >"${CAPTURE}/g11.stdin"
      case "${STUB_G11:-real}" in
        empty) : >"${CAPTURE}/g11.out"; exit 0 ;;
        junk) echo "node: internal error at the checker" >&2; echo "junk-stdout-line from the checker" | tee "${CAPTURE}/g11.out"; exit 1 ;;
        ok-rc3) echo G11_OK | tee "${CAPTURE}/g11.out"; exit 3 ;;
      esac
      node "${RULES}" <"${CAPTURE}/g11.stdin" >"${CAPTURE}/g11.out" 2>&1; rc=$?
      cat "${CAPTURE}/g11.out"; exit "${rc}"
    fi
    # G5's read of the guard socket's folder: "uid mode", or STUB_G5 (unreadable: it fails).
    if [[ " $* " == *" --entrypoint stat "* ]]; then
      [[ "${STUB_G5:-65534 711}" != unreadable ]] || exit 1
      echo "${STUB_G5:-65534 711}"; exit 0
    fi
    # A read of the gateway's volume: node's script on stdin, the volume at /v.
    if [[ "${!#}" == - ]]; then
      v=""; for a in "$@"; do case "${a}" in *:/v:ro) v="${a%%:/v:ro}" ;; esac; done
      script="$(cat)"
      case "${script}" in
        *USERS_WITH_AGENTS*) cat "${STACKANS}" ;;
        *'lstatSync("/v/data/config.json")'*) if [[ -e "${VOLROOT}/${v}/data/config.json" ]]; then echo present; else echo absent; fi ;;
        *multiUser*) echo off ;;
      esac
    fi
    exit 0 ;;
  compose) ;;
  *) exit 0 ;;
esac

[[ "$*" != "compose version --short" ]] || { echo 2.33.1; exit 0; }
dir=""; prev=""
for a in "$@"; do [[ "${prev}" != --project-directory ]] || dir="${a}"; prev="${a}"; done
project="$(env_value "${dir}/.env" COMPOSE_PROJECT_NAME)"; project="${project:-mindstone-stack}"
vol="${VOLROOT}/${project}_gateway-runtime"
admin="${STATE}/admin-$(printf '%s' "${dir}" | cksum | cut -d' ' -f1)"
resolve=1; [[ " $* " != *" --no-env-resolution "* ]] || resolve=0
overlay=0; [[ " $* " != *"/compose.agent-sandboxes.yml "* ]] || overlay=1
override=0; [[ " $* " != *"/compose.override.yml "* ]] || override=1
case "$*" in
  *" config --profiles") printf 'ollama\nshared-sandbox\n' ;;
  *" config --images "*) case "${!#}" in sandbox-guard | sandbox-manager) echo "${project}-sandbox-control" ;; *) echo "${project}-${!#}" ;; esac ;;
  *" config "*) config_json "${dir}" "${project}" "${resolve}" "${overlay}" "${override}" ;;
  *" build" | *" build sandbox" | *" build gateway")
    # STUB_BUILD_FAILS=1: the stack's build fails, before any image is made.
    [[ -z "${STUB_BUILD_FAILS:-}" ]] || { echo "stub: build failed" >&2; exit 1; }
    for n in gateway sandbox egress console sandbox-control; do printf 'sha256:%s-%s%s' "${n}" "${RANDOM}" "${RANDOM}" >"$(img "${project}-${n}")"; done ;;
  # STUB_SRM_FAILS=1: the shared sandbox can't be stopped and removed.
  *" --profile shared-sandbox rm --stop --force sandbox") [[ -z "${STUB_SRM_FAILS:-}" ]] || exit 1 ;;
  # compose run makes the service's volumes.
  *" run --rm --no-deps -T --entrypoint node gateway -") mkdir -p "${vol}"; cat >/dev/null; echo HAS_VERIFIER ;;
  *" run --rm --no-deps -T --entrypoint node console -")
    cat >/dev/null; printf 'PUBLIC_KEY=ed25519:%s=\nKEY_ID=0123456789abcdef\n' "$(printf 'A%.0s' {1..43})" ;;
  *"scripts/stack-users-agents.mjs check "*) mkdir -p "${vol}"; echo 'USERS_AGENTS_OK {"enabled":true}' ;;
  # The apply step runs through the entrypoint, which writes the config first; STUB_APPLY_FAILS: then it fails.
  *"scripts/stack-users-agents.mjs apply "*)
    mkdir -p "${vol}/data"; echo '{}' >"${vol}/data/config.json"
    [[ -z "${STUB_APPLY_FAILS:-}" ]] || exit 1
    echo 'USERS_AGENTS_OK {"enabled":true,"turned_on":true}' ;;
  # The gateway starts and writes its config.
  *" up -d --remove-orphans") mkdir -p "${vol}/data"; [[ -e "${vol}/data/config.json" ]] || echo '{}' >"${vol}/data/config.json" ;;
  *mongosh*"findOne({ email:"*) if [[ -e "${admin}" ]]; then echo OK:ADMIN; else echo OK:none; fi ;;
  *mongosh*"countDocuments("*) echo OK:0 ;;
  *" exec -T console npm run --silent create-user -- "*) IFS= read -r _; : >"${admin}"; echo "User created successfully!" ;;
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
case " ${a[*]} " in *" ls-files --stage "* | *" config --file "* | *" config --system "* | " --exec-path ") exec "${REAL_GIT}" "$@" ;; esac
case "${a[0]:-}" in --version) echo "git version 2.50.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
exit 1
EOF
cat >"${STUB}/uname" <<'EOF'
#!/usr/bin/env bash
f="${ENGINES}/${STUB_ENGINE:-native}.uname"
case "${1:-}" in -s) sed -n 1p "${f}" ;; -r) sed -n 2p "${f}" ;; -n) sed -n 3p "${f}" ;; *) sed -n 1p "${f}" ;; esac
EOF
# stat: an owner from FAKE_OWNERS (path<TAB>uid<TAB>gid) and a socket's group from FAKE_GIDS (path<TAB>gid, recorded in
# CALLS); the real stat otherwise.
cat >"${STUB}/stat" <<'EOF'
#!/usr/bin/env bash
last="${*: -1}"
if [[ "${1:-} ${2:-}" == "-c %u %g" || "${1:-} ${2:-}" == "-f %u %g" ]]; then
  ids="$(awk -F'\t' -v p="${last}" '$1 == p { print $2 " " $3; exit }' "${FAKE_OWNERS}")"
  if [[ -n "${ids}" ]]; then echo "${ids}"; exit 0; fi
fi
if [[ "${1:-} ${2:-}" == "-c %g" || "${1:-} ${2:-} ${3:-}" == "-L -c %g" ]]; then
  gid="$(awk -F'\t' -v p="${last}" '$1 == p { print $2; exit }' "${FAKE_GIDS}")"
  if [[ -n "${gid}" ]]; then echo "stat $*" >>"${CALLS}"; echo "${gid}"; exit 0; fi
fi
for s in /usr/bin/stat /bin/stat; do [[ -x "${s}" ]] && exec "${s}" "$@"; done
exit 1
EOF
cat >"${STUB}/findmnt" <<'EOF'
#!/usr/bin/env bash
t="$(awk -F'\t' -v p="${*: -1}" '$1 == p { print $2; exit }' "${FAKE_FS}")"
if [[ -n "${t}" ]]; then echo "${t}"; exit 0; fi
for f in /usr/bin/findmnt /bin/findmnt; do [[ -x "${f}" ]] && exec "${f}" "$@"; done
exit 1
EOF
cat >"${STUB}/lsattr" <<'EOF'
#!/usr/bin/env bash
p="${*: -1}"
f="$(awk -F'\t' -v p="${p}" '$1 == p { print $2; exit }' "${FAKE_ATTRS}")"
printf '%s %s\n' "${f:---------------e-------}" "${p}"
EOF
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
export HOME="${PARENT}/home"; mkdir -p "${HOME}"
REALHOME="${PARENT}/realhome"; mkdir -p "${REALHOME}"
ME="$(id -u)"
printf '%s\t%s\n' "${ME}" "${REALHOME}" 1500 /home/projtest >"${ACCOUNTS}"
E_NAMES=(MINDSTONE_SANDBOX_MEMORY MINDSTONE_SANDBOX_CPUS MINDSTONE_SANDBOX_PIDS MINDSTONE_SANDBOX_WORKSPACE_SIZE MINDSTONE_EGRESS_UPSTREAM
  MINDSTONE_EGRESS_UPSTREAM_NAMES MINDSTONE_AGENT_SANDBOXES MINDSTONE_INSTALL_ID MINDSTONE_DOCKER_SOCKET MINDSTONE_DOCKER_SOCKET_GID
  MINDSTONE_GUARD_SOCKET_GID MINDSTONE_SANDBOX_IMAGE MINDSTONE_SANDBOX_MAX_RUNNING MINDSTONE_SANDBOX_RUNTIME MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4
  MINDSTONE_PROJECT_AGENT MINDSTONE_ENGINE_CLASS MINDSTONE_ENGINE_VERDICT)
unset "${E_NAMES[@]}" XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF MINDSTONE_PROJECT DOCKER_HOST \
  DOCKER_CONTEXT COMPOSE_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME MINDSTONE_PROJECT_DIR MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID \
  MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_SCRATCH_SIZE MINDSTONE_PROJECT_ID MINDSTONE_UPDATER_RUNNING MINDSTONE_OLLAMA_BASE_URL \
  STUB_ENGINE STUB_G11 STUB_G5 STUB_APPLY_FAILS STUB_WATCH_DIR STUB_REAL_CONFIG STUB_BUILD_FAILS STUB_SRM_FAILS STUB_RM_FAIL STUB_RELIST_FAIL \
  WSL_DISTRO_NAME DIAG
P="${PARENT}/projects"; mkdir -p "${P}"
mkrepo() { mkdir -p "$1"; "${REAL_GIT}" -C "$1" -c init.defaultBranch=main init -q; printf 'extends Node\n' >"$1/main.gd"; "${REAL_GIT}" -C "$1" add main.gd; "${REAL_GIT}" -C "$1" -c user.name=t -c user.email=t@example.com commit -qm init; }
GAME="${P}/game"; GAME2="${P}/game2"
mkrepo "${GAME}"; mkrepo "${GAME2}"
# Owned by uid 1500 (an account here, above UID_MIN), on ext4 without casefold, whatever this machine's folders are.
for g in "${GAME}" "${GAME2}"; do printf '%s\t1500\t1500\n' "${g}" >>"${FAKE_OWNERS}"; printf '%s\text4\n' "${g}" >>"${FAKE_FS}"; done
CON="${TMP_DIR}/console-checkout"
mkdir -p "${CON}/mindstone" "${CON}/packages/api/markers"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${CON}/mindstone/.env.example"
# A Console that signs: no Users' agents read stops a run for want of one.
printf 'This release of the Console signs forwarded identity.\n' >"${CON}/packages/api/markers/signed-identity-signer-v1"
S="${PARENT}/stacks"; mkdir -p "${S}"
SHA=1111111111111111111111111111111111111111
OTHER_ID=0123456789abcdef0123456789abcdef

# run DIR [ARGS...]: the installer on DIR, stubs first on PATH, its own TMPDIR, the compose project RUN_PROJECT (else
# ms-<folder name>); sets out and rc.
run() {
  local dir="$1"; shift
  : >"${CALLS}"; rm -f "${CAPTURE}"/*
  rc=0
  out="$(PATH="${STUB}:${ACCT}:${PATH}" TMPDIR="${ITMP}" MINDSTONE_PROJECT="${RUN_PROJECT:-ms-$(basename "${dir}")}" bash "${INSTALLER}" --dir "${dir}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" "$@" </dev/null 2>&1)" || rc=$?
}
# fresh DIR [KEY=VALUE...]: a new install folder; with keys, one an earlier run left (the marker and a .env with them).
fresh() {
  local dir="$1" kv; shift
  rm -rf "${dir}"
  [[ $# -gt 0 ]] || return 0
  mkdir -p "${dir}"; printf 'This folder is a MindStone stack install (install-stack.sh).\n' >"${dir}/.mindstone-stack"
  for kv in "$@"; do printf '%s\n' "${kv}" >>"${dir}/.env"; done
  chmod 600 "${dir}/.env"
}
# in_order REGEX...: each matches a line of CALLS after the line the one before it matched (ERE).
in_order() { RES="$(printf '%s\n' "$@")" awk 'BEGIN { n = split(ENVIRON["RES"], re, "\n"); k = 1 } k <= n && $0 ~ re[k] { k++ } END { exit k > n ? 0 : 1 }' "${CALLS}"; }
called() { grep -qE -- "$1" "${CALLS}"; }
nothing_built() { ! grep -qE "^docker compose .* (build|up)( |$)" "${CALLS}"; }
# The -f files of every compose call, one line per distinct order. Left out: G11's two reads (every profile on, ollama's
# among them) and the gateway's build from the stack's own files, each without compose.override.yml on purpose (their
# own rows: G11BASE, G11ORDER), and the build rollback's two image-name reads (one of them without it, for that build).
files_order() { grep "^docker compose --project-directory " "${CALLS}" | grep -v -- " --profile ollama .*config --format json" | grep -vE -- " (build gateway|config --format json --no-env-resolution) [|] shell:" | sed 's/ | shell:.*//' | while IFS= read -r line; do
  printf '%s\n' "$(grep -o -- "-f [^ ]*" <<<"${line}" | sed 's/^-f //' | xargs -n1 basename | tr '\n' ' ')"; done | sort -u || true; }
# The project folder's refusals (#618's project_refuse texts): per-agent sandboxes have their own words.
no_project_words() { [[ "${out}" != *"Refusing "* && "${out}" != *"the folder's ownership can't be set safely"* && "${out}" != *"the sandbox needs Linux containers"* && "${out}" != *"with a project folder"* && "${out}" != *"where this path isn't this folder"* ]]; }
has_obj() { grep -q "^$1 $2 " "${OBJS}"; }
# seed DIR ID: this install's containers and networks as its guard would have made them (a project sandbox and a "none"
# one, each with its network), its gateway, egress, guard and manager, and another install's sandbox and network.
seed() {
  local d="$1" id="$2" p c=com.docker.compose
  p="ms-$(basename "$1")"
  cat >"${OBJS}" <<DB
container gw running com.mindstone.stack=${id},${c}.project=${p},${c}.service=gateway,${c}.project.working_dir=${d}
container eg running com.mindstone.stack=${id},${c}.project=${p},${c}.service=egress,${c}.project.working_dir=${d}
container guard running ${c}.project=${p},${c}.service=sandbox-guard,${c}.project.working_dir=${d}
container mgr running ${c}.project=${p},${c}.service=sandbox-manager,${c}.project.working_dir=${d}
container sbxp running com.mindstone.install=${id},com.mindstone.sandbox=1,com.mindstone.sandbox.project=approved,com.mindstone.sandbox.id=sidp
container sbxn running com.mindstone.install=${id},com.mindstone.sandbox=1,com.mindstone.sandbox.project=none,com.mindstone.sandbox.id=sidn
network netp - com.mindstone.install=${id},com.mindstone.sandbox.id=sidp
network netn - com.mindstone.install=${id},com.mindstone.sandbox.id=sidn
container sbxo running com.mindstone.install=${OTHER_ID},com.mindstone.sandbox=1,com.mindstone.sandbox.project=approved,com.mindstone.sandbox.id=sido
network neto - com.mindstone.install=${OTHER_ID},com.mindstone.sandbox.id=sido
DB
}
ours_gone_theirs_kept() { ! has_obj container sbxp && ! has_obj container sbxn && ! has_obj network netp && ! has_obj network netn && has_obj container sbxo && has_obj network neto && ! grep -qE "^docker (rm -f|network rm) .*(sbxo|neto)" "${CALLS}"; }
# The stack's engine verdict, all of it: accepted or refused:<reason>.
verdict_is() {
  local d="$1" want="$2" v
  v="$(value "${d}" MINDSTONE_ENGINE_VERDICT)"
  [[ "${want}" != accepted || "${v}" == accepted ]] && [[ "${want}" != refused || "${v}" == refused:* ]] &&
    [[ -n "$(value "${d}" MINDSTONE_ENGINE_CLASS)" && "$(value "${d}" MINDSTONE_ENGINE_RECORDED_AT)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}
VERDICT_KEYS=(MINDSTONE_ENGINE_CLASS MINDSTONE_ENGINE_VERDICT MINDSTONE_ENGINE_VERSION MINDSTONE_ENGINE_API MINDSTONE_ENGINE_LIMITS MINDSTONE_ENGINE_SECCOMP MINDSTONE_ENGINE_LSM MINDSTONE_ENGINE_RECORDED_AT)
no_verdict() { local k; for k in "${VERDICT_KEYS[@]}"; do ! has_key "$1" "${k}" || return 1; done; }
# The keys a re-run must keep as they are.
kept_keys() { local k; for k in MINDSTONE_AGENT_SANDBOXES MINDSTONE_INSTALL_ID MINDSTONE_DOCKER_SOCKET MINDSTONE_DOCKER_SOCKET_GID MINDSTONE_GUARD_SOCKET_GID MINDSTONE_SANDBOX_IMAGE MINDSTONE_SANDBOX_MAX_RUNNING COMPOSE_FILE MINDSTONE_ENGINE_CLASS MINDSTONE_ENGINE_VERDICT MINDSTONE_ENGINE_VERSION MINDSTONE_ENGINE_API MINDSTONE_ENGINE_LIMITS MINDSTONE_ENGINE_SECCOMP MINDSTONE_ENGINE_LSM; do printf '%s=%s\n' "${k}" "$(value "$1" "${k}")"; done; }
T_REFUSE="--agent-sandboxes: per-agent sandboxes can't be set up here: "
T_FALL="Per-agent sandboxes aren't set up, so this install uses the shared sandbox: "
# (OVR) Per-agent sandboxes don't use compose.override.yml: the refusal (the stored key, the updater's run,
# --agent-sandboxes), word for word, and a fresh default's fallback reason, word for word.
T_OVR="Per-agent sandboxes don't use compose.override.yml. Move its settings into the installer's options, or remove it. To keep the override, run with --no-agent-sandboxes. Nothing was changed."
T_OVR_REASON="there is a compose.override.yml here, and per-agent sandboxes don't use one. To set them up, move its settings into the installer's options or remove it, then run the installer with --agent-sandboxes; to keep the override, keep the shared sandbox, which needs nothing more"
T_NATIVE_SHOWN="native-linux engine, Ubuntu 24.04.1 LTS, Docker 27.3.1"
# The harmless override (a console environment variable, a key G9K would allow): refused in per-agent mode all the same.
OVR_HARMLESS=$'services:\n  console:\n    environment:\n      SMOKE_FIXTURE_OVERRIDE: "1"\n'
# no_override_read: no docker compose call of the run names compose.override.yml (before or after a refusal).
no_override_read() { ! grep -qE "^docker compose .*/compose\.override\.yml( |$)" "${CALLS}"; }
# override_in_build_up: the stack's build and up ran, and each of them read compose.override.yml.
override_in_build_up() {
  local lines
  lines="$(grep -E "^docker compose .*( build [|] shell:| up -d --remove-orphans [|] shell:)" "${CALLS}" || true)"
  grep -qE " build [|] shell:" <<<"${lines}" && grep -qE " up -d --remove-orphans [|] shell:" <<<"${lines}" && ! grep -qvF "/compose.override.yml " <<<"${lines}"
}
# fresh_override DIR: a new install folder (the marker only) that already has the harmless compose.override.yml.
fresh_override() {
  rm -rf "$1"; mkdir -p "$1"
  printf 'This folder is a MindStone stack install (install-stack.sh).\n' >"$1/.mindstone-stack"
  printf '%s' "${OVR_HARMLESS}" >"$1/compose.override.yml"
}
RX_UP=' up -d --remove-orphans [|] shell:'
RX_RECREATE=' up -d --no-deps --force-recreate sandbox-guard sandbox-manager [|] shell:'
RX_BUILD=' build [|] shell:'
RX_SBUILD=' --profile shared-sandbox build sandbox [|] shell:'
RX_GWBUILD=' build gateway [|] shell:'
RX_SRM=' --profile shared-sandbox rm --stop --force sandbox [|] shell:'
RX_STOPCTL=' stop sandbox-manager sandbox-guard [|] shell:'
RX_DOWN=' down --remove-orphans [|] shell:'
RX_G11='^docker run .* scripts/agent-sandbox-compose-rules.mjs$'
RX_G5='^docker run .* --entrypoint stat '

echo "== the stand-ins are what the installer runs =="
check P0 "docker, stat, uname and getent on the installer's PATH are this smoke's stand-ins" '[[ "$(PATH="${STUB}:${ACCT}:${PATH}" command -v docker)" == "${STUB}/docker" && "$(PATH="${STUB}:${ACCT}:${PATH}" command -v stat)" == "${STUB}/stat" && "$(PATH="${STUB}:${ACCT}:${PATH}" command -v uname)" == "${STUB}/uname" && "$(PATH="${STUB}:${ACCT}:${PATH}" command -v getent)" == "${ACCT}/getent" ]]'

echo "== (D6) the version floor, in bash and in the guard =="
BASH_FLOOR="$(sed -n 's/^AGENT_ENGINE_MIN_VERSIONS="\(.*\)"$/\1/p' "${INSTALLER}")"
GUARD_FLOOR="$(sed -n 's/^const MIN_VERSIONS = \[\(.*\)\];$/\1/p' "${ROOT}/sandbox/control/guard.mjs" | sed 's/\], *\[/ /g; s/[][]//g; s/, */./g')"
check D6 "the bash copy of the version floor (AGENT_ENGINE_MIN_VERSIONS) equals sandbox/control/guard.mjs's MIN_VERSIONS" '[[ -n "${BASH_FLOOR}" && "${BASH_FLOOR}" == "${GUARD_FLOOR}" ]]'
# Option (b)'s mark before the approval keys (round 2's nit 2): a signal between two .env writes can't be sent from the
# stand-ins, so the order is read from the installer's text: the mark's write comes before the first approval key's.
# The two line numbers are read inside the row's condition (check's eval, where a grep that finds nothing fails the row
# by name instead of ending the smoke under pipefail); DIAG reads them again only to print them.
pend_at() { grep -nF 'env_set "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}" <<<"1"' "${INSTALLER}" | head -n 1 | cut -d: -f1; }
keys_at() { grep -nF 'env_set "${ENV_FILE}" MINDSTONE_PROJECT_DIR <<<"${PROJECT_DIR}"' "${INSTALLER}" | head -n 1 | cut -d: -f1; }
DIAG="the mark's write at line $(pend_at || true), the first approval key's at line $(keys_at || true)"
check D4 "option (b)'s mark is written before the first approval key, so a signal between them can't leave a new approval unmarked" 'PEND_AT="$(pend_at)"; KEYS_AT="$(keys_at)"; [[ -n "${PEND_AT}" && -n "${KEYS_AT}" && "${PEND_AT}" -lt "${KEYS_AT}" ]]'
DIAG=""

echo "== a fresh per-agent install with a project folder (PA) =="
PA="${S}/pa"
run "${PA}" --project "${GAME}"
out_pa="${out}"
PA_ID="$(value "${PA}" MINDSTONE_INSTALL_ID)"
check IN2 "a fresh default on a native engine installs per-agent sandboxes" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* && "$(value "${PA}" MINDSTONE_AGENT_SANDBOXES)" == 1 && -f "${PA}/compose.agent-sandboxes.yml" ]]'
check IN2 ".env: the install id is 32 lower-case hex" '[[ "${PA_ID}" =~ ^[0-9a-f]{32}$ ]]'
check IN2 ".env: the guard socket's group is 10403, the sandbox image <project>-sandbox, the running ceiling 16" '[[ "$(value "${PA}" MINDSTONE_GUARD_SOCKET_GID)" == 10403 && "$(value "${PA}" MINDSTONE_SANDBOX_IMAGE)" == ms-pa-sandbox && "$(value "${PA}" MINDSTONE_SANDBOX_MAX_RUNNING)" == 16 ]]'
check IN2 ".env: the engine verdict, accepted, with its class, version, API, limits, seccomp, LSM and time" 'verdict_is "${PA}" accepted && [[ "$(value "${PA}" MINDSTONE_ENGINE_CLASS)" == native-linux && "$(value "${PA}" MINDSTONE_ENGINE_VERSION)" == 27.3.1 && "$(value "${PA}" MINDSTONE_ENGINE_API)" == 1.24-1.47 && "$(value "${PA}" MINDSTONE_ENGINE_LIMITS)" == "memory=true,pids=true,cpu=true,swap=true" && "$(value "${PA}" MINDSTONE_ENGINE_SECCOMP)" == builtin && "$(value "${PA}" MINDSTONE_ENGINE_LSM)" == apparmor ]]'
check IN4 "the engine socket in .env is the endpoint's own socket" '[[ "$(value "${PA}" MINDSTONE_DOCKER_SOCKET)" == "${SOCK}" ]]'
check IN4 "the engine socket's gid in .env is stat's answer for it, read through a symlinked socket too (stat -L)" '[[ "$(value "${PA}" MINDSTONE_DOCKER_SOCKET_GID)" == "$(gid_of "${SOCK}")" ]] && grep -qxF "stat -L -c %g ${SOCK}" "${CALLS}"'
check IN5 "every compose call: compose.yml, the overlay, then compose.project.yml" '[[ "$(files_order)" == "compose.yml compose.agent-sandboxes.yml compose.project.yml " ]]'
check IN5 "COMPOSE_FILE in .env lists the same files in the same order" '[[ "$(value "${PA}" COMPOSE_FILE)" == "compose.yml:compose.agent-sandboxes.yml:compose.project.yml" ]]'
check IN7 "the sandbox image is built with the shared-sandbox profile, after the stack's build and before up" 'in_order "${RX_BUILD}" "${RX_SBUILD}" "${RX_UP}"'
check IN7 "after up, the guard and the manager are force-recreated, then G5 reads the guard socket's folder" 'in_order "${RX_BUILD}" "${RX_UP}" "${RX_RECREATE}" "${RX_G5}"'
check G11 "the compose files are checked (G11) after the gateway's build from the stack's own files, and before the stack's build, the sandbox image's build and up" 'in_order "${RX_GWBUILD}" "${RX_G11}" "${RX_BUILD}" "${RX_SBUILD}" "${RX_UP}" && ! in_order "${RX_BUILD}" "${RX_G11}" && [[ "${out}" == *"keep the engine guard'"'"'s boundary (G11)"* ]]'
# The checker's docker run, word for word: nothing more (no mount, env file, -e, network or privilege) and nothing less.
# The image is the gateway's in the resolved config, else Compose's own name (the stand-in config names none).
G11_ARGV="run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node ms-pa-gateway scripts/agent-sandbox-compose-rules.mjs"
argv="$(paste -sd' ' - <"${CAPTURE}/g11.argv" 2>/dev/null || true)"
DIAG="captured: ${argv}"
check C2 "the checker's docker run is exactly run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node <image> scripts/agent-sandbox-compose-rules.mjs" '[[ "${argv}" == "${G11_ARGV}" ]]'
DIAG=""
check IN8 "with a project folder and no --project-agent, the project agent is default" '[[ "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == default && "${out}" == *"the project folder goes to default only"* ]]'
check UP3 "a fresh default says what per-agent sandboxes change, before the build" 'pre="${out%%Building and starting the stack*}"; [[ "${pre}" == *"What per-agent sandboxes change for your own agents (on by default for a fresh install on this engine; --no-agent-sandboxes keeps the shared sandbox):"* && "${pre}" == *"Engine: native-linux engine, Ubuntu 24.04.1 LTS, Docker 27.3.1. The engine guard runs as uid 65534 in the Docker socket'"'"'s group ($(gid_of "${SOCK}")), which gives it"* && "${pre}" == *"control of Docker, and so root on this machine. It is the only service with it, and it makes only this install'"'"'s sandboxes."* && "${pre}" != *"(not root)"* ]]'
check C4 "the fresh install's recorded decision is gone once the install completes" '! has_key "${PA}" MINDSTONE_AGENT_SANDBOXES_FRESH'

echo "== (IN2) (E) (C2) (D4) a re-run with the stack's variables in the shell and sentinels in the env files =="
# With the real docker compose here, G11's two reads go to it (STUB_REAL_CONFIG), so the sentinel rows below check what
# compose really prints, through the installer's own pipe. Without it they fail, unless SMOKE_ALLOW_NO_COMPOSE=1.
STUB_REAL=""; [[ -z "${REAL_COMPOSE}" ]] || STUB_REAL=1
kept_before="$(kept_keys "${PA}")"
SENT_GW="sentinel-gateway-env-7f3a"; SENT_CON="sentinel-console-env-91c2"; SENT_UP="sentinel-upstream-pass-5d8e"
printf 'SMOKE_SENTINEL=%s\n' "${SENT_GW}" >>"${PA}/gateway.env" 2>/dev/null || true
printf 'SMOKE_SENTINEL=%s\n' "${SENT_CON}" >>"${PA}/console.env" 2>/dev/null || true
env_put "${PA}" MINDSTONE_EGRESS_UPSTREAM "http://proxyuser:${SENT_UP}@proxy.example:3128" 2>/dev/null || true
seed "${PA}" "${PA_ID}"
MINDSTONE_SANDBOX_MEMORY=1m MINDSTONE_SANDBOX_CPUS=64 MINDSTONE_SANDBOX_PIDS=1 MINDSTONE_SANDBOX_WORKSPACE_SIZE=99g \
  MINDSTONE_EGRESS_UPSTREAM=http://shell-proxy.example:1 MINDSTONE_EGRESS_UPSTREAM_NAMES=shell MINDSTONE_AGENT_SANDBOXES=0 \
  MINDSTONE_INSTALL_ID="${OTHER_ID}" MINDSTONE_DOCKER_SOCKET=/tmp/evil.sock MINDSTONE_DOCKER_SOCKET_GID=0 MINDSTONE_GUARD_SOCKET_GID=0 \
  MINDSTONE_SANDBOX_IMAGE=evil MINDSTONE_SANDBOX_MAX_RUNNING=999 MINDSTONE_SANDBOX_RUNTIME=runc MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4=0 \
  MINDSTONE_PROJECT_AGENT=evil MINDSTONE_ENGINE_CLASS=native-linux MINDSTONE_ENGINE_VERDICT=accepted STUB_REAL_CONFIG="${STUB_REAL}" run "${PA}"
DIAG="rc ${rc}; $(tail -n 6 <<<"${out}")"
check IN2 "a re-run keeps the per-agent keys as they were" '[[ "${rc}" == 0 && "$(kept_keys "${PA}")" == "${kept_before}" ]]'
check E "the stack's variables exported in the shell never reach docker compose (dc unsets each)" '[[ "${rc}" == 0 && "$(grep -c "^docker compose --project-directory " "${CALLS}")" -ge 5 ]] && ! grep "^docker compose --project-directory " "${CALLS}" | grep -qv "[|] shell:$"'
check E "and .env keeps its own values (the install id, the project agent, the groups)" '[[ "$(value "${PA}" MINDSTONE_INSTALL_ID)" == "${PA_ID}" && "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == default && "$(value "${PA}" MINDSTONE_GUARD_SOCKET_GID)" == 10403 ]]'
check IN5 "a re-run: every compose call, the same files in the same order" '[[ "$(files_order)" == "compose.yml compose.agent-sandboxes.yml compose.project.yml " ]]'
DIAG=""
# (C2) The sentinels, as ruled: the env files' never in the checker's stdin; the interpolated .env one in its stdin
# only, never in its output, the installer's output or any file in the install folder (but .env) or its TMPDIR.
if [[ -n "${REAL_COMPOSE}" ]]; then
  DIAG="$(cat "${CAPTURE}/real-compose" 2>/dev/null | cut -c1-300); checker: $(head -c 400 "${CAPTURE}/g11.out" 2>/dev/null); rc ${rc}; $(tail -n 4 <<<"${out}")"
  check C2 "G11's two reads ran through the real docker compose config --no-env-resolution, and the checker answered G11_OK" '[[ "$(grep -c -- " config --format json --no-env-resolution" "${CAPTURE}/real-compose" 2>/dev/null)" == 2 ]] && grep -qx G11_OK "${CAPTURE}/g11.out"'
  check C2 "the real docker compose config: gateway.env's and console.env's values never reach the checker's stdin" '[[ -s "${CAPTURE}/g11.stdin" ]] && ! grep -qF -- "${SENT_GW}" "${CAPTURE}/g11.stdin" && ! grep -qF -- "${SENT_CON}" "${CAPTURE}/g11.stdin"'
  check C2 "the real docker compose config: an interpolated .env value (MINDSTONE_EGRESS_UPSTREAM) reaches the checker's stdin" 'grep -qF -- "${SENT_UP}" "${CAPTURE}/g11.stdin"'
  check C2 "the real docker compose config: and never the checker's output or the installer's output" '[[ -f "${CAPTURE}/g11.out" ]] && ! grep -qF -- "${SENT_UP}" "${CAPTURE}/g11.out" && [[ "${out}" != *"${SENT_UP}"* ]]'
  check C2 "the real docker compose config: nor any file in the install folder (but .env) or the installer's TMPDIR" '[[ -z "$(grep -rlF -- "${SENT_UP}" "${PA}" 2>/dev/null | grep -vxF "${PA}/.env" || true)" && -z "$(grep -rlF -- "${SENT_UP}" "${ITMP}" 2>/dev/null || true)" ]]'
  DIAG=""
else
  for what in "G11's two reads through the real docker compose" "gateway.env's and console.env's values never reach the checker's stdin" "an interpolated .env value reaches the checker's stdin" \
    "and never the checker's output or the installer's output" "nor any file in the install folder or the installer's TMPDIR"; do
    no_compose C2 "the real docker compose config: ${what}"
  done
fi
check D4 "no change of the approval: the manager and the guard aren't stopped and no sandbox is removed" '[[ "${rc}" == 0 ]] && ! called "${RX_STOPCTL}" && ! called "^docker rm " && ! called "^docker network rm " && has_obj container sbxp && has_obj network netp'

echo "== (D4) option (b): each approval key, changed =="
# d4 LABEL KEY=VALUE|- [ARGS...]: after a seed, .env's KEY set by hand (- none), then a run with ARGS.
d4() {
  local label="$1" edit="$2"; shift 2
  seed "${PA}" "${PA_ID}"
  [[ "${edit}" == - ]] || env_put "${PA}" "${edit%%=*}" "${edit#*=}"
  run "${PA}" "$@"
  check D4 "${label}: the manager and the guard stop, the gateway and egress leave the old project sandbox's network, the sandbox then its network are removed, then up" '[[ "${rc}" == 0 ]] && in_order "${RX_STOPCTL}" "^docker network disconnect -f netp gw$" "^docker rm -f sbxp$" "^docker network rm netp$" "${RX_UP}" && in_order "${RX_STOPCTL}" "^docker network disconnect -f netp eg$" "^docker rm -f sbxp$"'
  check D4 "${label}: the none sandbox and its network stay, and so do another install's" '! has_obj container sbxp && ! has_obj network netp && has_obj container sbxn && has_obj network netn && has_obj container sbxo && has_obj network neto && ! grep -qE "^docker (rm -f|network rm) .*(sbxn|netn|sbxo|neto)" "${CALLS}"'
}
d4 "the project agent" - --project-agent coder
check IN8 "--project-agent coder is stored in .env and named in the summary" '[[ "${rc}" == 0 && "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == coder && "${out##*MindStone is running.}" == *"the project folder goes to coder only"* ]]'
run "${PA}"
check IN8 "a bare re-run keeps the stored project agent" '[[ "${rc}" == 0 && "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == coder ]]'
d4 "the project folder" - --project "${GAME2}"
d4 "the folder's id" "MINDSTONE_PROJECT_ID=native-linux:1:1"
d4 "the folder's case" "MINDSTONE_PROJECT_CASELESS=1"
d4 "the folder's uid" "MINDSTONE_SANDBOX_UID=1501"
d4 "the folder's gid" "MINDSTONE_SANDBOX_GID=1501"
# A reset that fails part-way (docker rm of the old project sandbox fails): the new approval is kept with its mark, so a
# plain re-run, whose approval no longer changes, still removes the old sandbox, then drops the mark.
seed "${PA}" "${PA_ID}"
STUB_RM_FAIL=sbxp run "${PA}" --project-agent tester
d4p_rc="${rc}"; d4p_mark="$(value "${PA}" MINDSTONE_AGENT_PROJECT_RESET_PENDING)"; d4p_agent="$(value "${PA}" MINDSTONE_PROJECT_AGENT)"
check D4 "a reset whose docker rm fails: the run fails, and .env keeps the new approval with the mark" '[[ "${d4p_rc}" != 0 && "${d4p_mark}" == 1 && "${d4p_agent}" == tester ]] && has_obj container sbxp'
run "${PA}"
DIAG="rc ${rc}; $(grep -E "^docker (rm|network rm|stop)|stop sandbox-manager" "${CALLS}" | head -n 8 || true)"
check D4 "a plain re-run after a failed reset removes the old project sandbox, then drops the mark" '[[ "${rc}" == 0 ]] && in_order "${RX_STOPCTL}" "^docker rm -f sbxp$" "${RX_UP}" && ! has_obj container sbxp && ! has_key "${PA}" MINDSTONE_AGENT_PROJECT_RESET_PENDING && has_obj container sbxn'
DIAG=""

echo "== (IN8) --project-agent =="
run "${PA}" --project-agent main
check IN8 "the default agent's alias (routing.defaultAgentId) is kept as default, with its log line" '[[ "${rc}" == 0 && "${out}" == *"--project-agent main: that is the default agent'"'"'s alias (routing.defaultAgentId), so it is kept as default, the name its sandbox has."* && "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == default ]]'
# in8_refused LABEL WANT ARGS...: on PA, refused naming WANT, .env byte-equal, nothing built.
in8_refused() {
  local label="$1" want="$2" before; shift 2
  before="$(file_sha "${PA}/.env")"
  run "${PA}" "$@"
  check IN8 "${label}: refused, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"${want}"* && "$(file_sha "${PA}/.env")" == "${before}" ]] && nothing_built'
}
LONG_ID="a$(printf 'b%.0s' {1..64})"
in8_refused "an id with upper case (Coder)" "--project-agent Coder: not an agent id the installer can keep in .env" --project-agent Coder
in8_refused "an id of 65 characters" "--project-agent ${LONG_ID}: not an agent id the installer can keep in .env" --project-agent "${LONG_ID}"
in8_refused "with --no-project" "--project-agent and --no-project can't be combined" --project-agent coder --no-project
in8_refused "with --uninstall" "--uninstall can't be combined with --agent-sandboxes, --no-agent-sandboxes or --project-agent" --uninstall --project-agent coder
check IN8 "with --uninstall: refused before any docker call" '[[ ! -s "${CALLS}" ]]'

echo "== (G5) the guard socket's folder =="
g5_fails() { # LABEL STUB_G5 SHOWN
  local label="$1" shown="$3"
  STUB_G5="$2" run "${PA}"
  check G5 "${label}: the run fails naming the owner and mode, and stops the guard and the manager" '[[ "${rc}" != 0 && "${out}" == *"the guard socket'"'"'s folder (the ms-pa_guard-socket volume) is owned by uid ${shown}, not by the engine guard (65534) with mode 0711 or 0750"* ]] && in_order "${RX_RECREATE}" "${RX_G5}" "${RX_STOPCTL}"'
}
g5_fails "owned by root" "0 711" "0 with mode 711"
check G5 "the failure says to remove the guard's and the manager's containers before the volume, from the install folder" '[[ "${out}" == *"(cd \"${PA}\" && docker compose rm -sf sandbox-guard sandbox-manager && docker volume rm ms-pa_guard-socket)"* ]]'
g5_fails "owned by the manager's uid" "10402 750" "10402 with mode 750"
g5_fails "mode 0755" "65534 755" "65534 with mode 755"
g5_fails "unreadable" unreadable "(unreadable) with mode (unreadable)"
STUB_G5="65534 750" run "${PA}"
check G5 "owned by 65534 with mode 0750: the run goes ahead" '[[ "${rc}" == 0 ]] && called "${RX_G5}" && ! in_order "${RX_G5}" "${RX_STOPCTL}"'

echo "== (OVR) a compose.override.yml on a per-agent install: refused =="
# The ruled order: a per-agent re-run (the stored key) with an override present stops at the mode decision, before any
# docker compose call reads the override. This one binds the Docker socket on the console.
ovr_before="$(file_sha "${PA}/.env")"
printf 'services:\n  console:\n    volumes:\n      - /var/run/docker.sock:/var/run/docker.sock\n' >"${PA}/compose.override.yml" 2>/dev/null || true
run "${PA}"
DIAG="rc ${rc}; $(grep -F "compose.override.yml" <<<"${out}" | head -n 3 || true)"$'\n'"override reads: $(grep -E "^docker compose .*/compose\.override\.yml" "${CALLS}" | sed 's/ | shell:.*//' | head -n 3 || true)"
check OVR "a per-agent re-run (the stored key) with a compose.override.yml: refused with the exact text, rc non-zero, .env byte for byte, nothing built, and no docker compose call reads the override" '[[ "${rc}" != 0 && "${out}" == *"${T_OVR}"* && "$(file_sha "${PA}/.env")" == "${ovr_before}" && -f "${PA}/compose.override.yml" ]] && nothing_built && no_override_read'
DIAG=""
rm -f "${PA}/compose.override.yml"
# A link counts as one, even a link to nothing (which docker compose itself would skip).
ln -s "${PA}/no-such-override.yml" "${PA}/compose.override.yml"
run "${PA}"
DIAG="rc ${rc}; $(tail -n 3 <<<"${out}")"
check OVR "a per-agent re-run with compose.override.yml a link to nothing: refused with the exact text, .env byte for byte, nothing built" '[[ "${rc}" != 0 && "${out}" == *"${T_OVR}"* && "$(file_sha "${PA}/.env")" == "${ovr_before}" ]] && nothing_built'
DIAG=""
rm -f "${PA}/compose.override.yml"

echo "== (G11) the compose files' check refuses, and fails closed =="
# With no override allowed, G11 still runs on every per-agent run, over the stack's own files and .env: a .env value
# that points mongodb's data bind at the engine's data (FULL and BASE alike) is refused.
env_put "${PA}" MINDSTONE_MONGO_DATA /var/lib/docker
g11_before="$(file_sha "${PA}/.env")"
run "${PA}"
DIAG="rc ${rc}; $(grep -F "G11" <<<"${out}" | head -n 3 || true)"
check G11 "a .env value that binds the engine's data (MINDSTONE_MONGO_DATA=/var/lib/docker): refused before the stack's build and up, naming the rule, the service and the path" '[[ "${rc}" != 0 && "${out}" == *"the stack'"'"'s compose files break the engine guard'"'"'s boundary, so the stack wasn'"'"'t built or started (G11): "* && "${out}" == *"G9, nothing else reaches the engine, the host or the guard'"'"'s and the manager'"'"'s namespaces: mongodb binds /var/lib/docker."* ]] && called "${RX_G11}" && ! called "${RX_BUILD}" && ! called "${RX_UP}"'
DIAG=""
check G11 "and .env is put back byte for byte" '[[ "$(file_sha "${PA}/.env")" == "${g11_before}" ]]'
env_del "${PA}" MINDSTONE_MONGO_DATA
# The exit code the message must name is kept in want_rc: check evals its condition in its own frame, where $3 is the
# condition itself (this was the rows' failure at e30b8aa6: $3 never named the checker's exit code).
g11_closed() { # LABEL STUB_G11 RC
  want_rc="$3"
  STUB_G11="$2" run "${PA}"
  DIAG="rc ${rc}"$'\n'"checker calls: $(grep -E "agent-sandbox-compose-rules|--profile ollama .*config --format json| build gateway " "${CALLS}" | sed 's/ | shell:.*//' | cut -c1-160)"$'\n'"output: $(tail -n 15 <<<"${out}")"
  check G11 "$1: fails closed, before the stack's build and up, naming only the exit code (none of the checker's other output)" '[[ "${rc}" != 0 && "${out}" == *"the engine guard'"'"'s boundary couldn'"'"'t be checked in the MindStone-Agent image just built (G11: scripts/agent-sandbox-compose-rules.mjs exited ${want_rc} without G11_OK)"* && "${out}" != *"junk-stdout-line"* && "${out}" != *"node: internal error"* ]] && called "${RX_G11}" && ! called "${RX_BUILD}" && ! called "${RX_UP}"'
  DIAG=""
}
g11_closed "a checker that prints nothing and exits 0" empty 0
g11_closed "a checker that exits 1 without G11_OK" junk 1
g11_closed "a checker that prints G11_OK but exits 3" ok-rc3 3

echo "== (IN7) the shared sandbox that can't be removed in per-agent mode =="
STUB_SRM_FAILS=1 run "${PA}"
check IN7 "the shared sandbox can't be stopped and removed: the run fails before up, saying how to remove it" '[[ "${rc}" != 0 && "${out}" == *"the shared sandbox couldn'"'"'t be stopped and removed (docker compose rm sandbox failed), so the stack wasn'"'"'t started"* ]] && called "${RX_SRM}" && ! called "${RX_UP}"'

echo "== (IN3) a per-agent install whose engine can't run them now =="
before="$(file_sha "${PA}/.env")"
STUB_ENGINE=desktop-linux run "${PA}"
check IN3 "an earlier run's MINDSTONE_AGENT_SANDBOXES=1 on an untested engine: refused, naming --no-agent-sandboxes, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"Per-agent sandboxes (MINDSTONE_AGENT_SANDBOXES=1 in ${PA}/.env, from an earlier run) can'"'"'t run here: per-agent sandboxes haven'"'"'t been tested on this engine yet"* && "${out}" == *"Nothing was changed. To go back to the shared sandbox, run the installer with --no-agent-sandboxes."* && "$(file_sha "${PA}/.env")" == "${before}" ]] && nothing_built && no_project_words'

echo "== (UPD) the host updater =="
: >"${CALLS}"; rm -f "${CAPTURE}"/*; rc=0
out="$(PATH="${STUB}:${ACCT}:${PATH}" TMPDIR="${ITMP}" MINDSTONE_UPDATER_RUNNING=1 bash "${INSTALLER}" --dir "${PA}" --ref "${SHA}" --console-ref main </dev/null 2>&1)" || rc=$?
check UPD "the installer run as the updater runs it (--dir, --ref, --console-ref) keeps per-agent mode: the stored key, the overlay, G11, the recreate" '[[ "${rc}" == 0 && "$(value "${PA}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && called "/compose.agent-sandboxes.yml " && called "${RX_G11}" && called "${RX_RECREATE}"'
UPD_LOOP="$(awk '/^for f in \.env gateway\.env /,/^done$/' "${UPDATER}")"
BKT="${TMP_DIR}/updater-backup"; mkdir -p "${BKT}/files"
( set +e; DIR="${PA}"; BK="${BKT}"; eval "${UPD_LOOP}" ) || true
check UPD "the updater's backup (its own loop, run on this install) copies compose.agent-sandboxes.yml with .env" '[[ -n "${UPD_LOOP}" && -f "${BKT}/files/.env" ]] && cmp -s "${BKT}/files/compose.agent-sandboxes.yml" "${PA}/compose.agent-sandboxes.yml"'
# (OVR) A per-agent install, then an override added, then the updater's run (the stored key, no flag): refused.
printf '%s' "${OVR_HARMLESS}" >"${PA}/compose.override.yml"
upd_before="$(file_sha "${PA}/.env")"
: >"${CALLS}"; rm -f "${CAPTURE}"/*; rc=0
out="$(PATH="${STUB}:${ACCT}:${PATH}" TMPDIR="${ITMP}" MINDSTONE_UPDATER_RUNNING=1 bash "${INSTALLER}" --dir "${PA}" --ref "${SHA}" --console-ref main </dev/null 2>&1)" || rc=$?
DIAG="rc ${rc}; $(tail -n 3 <<<"${out}")"
check OVR "the updater's run (the stored key) on a per-agent install with a compose.override.yml added since: refused with the exact text, .env byte for byte, nothing built, no compose call reads the override" '[[ "${rc}" != 0 && "${out}" == *"${T_OVR}"* && "$(file_sha "${PA}/.env")" == "${upd_before}" && "$(value "${PA}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && nothing_built && no_override_read'
DIAG=""
rm -f "${PA}/compose.override.yml"

echo "== (IN6) --uninstall: the labeled sweep first =="
game2_before="$(tree_hash "${GAME2}")"
cp "${ROOT}/deploy/docker/compose.project-caseless.yml" "${PA}/compose.project-caseless.yml" 2>/dev/null || true
seed "${PA}" "${PA_ID}"
STUB_WATCH_DIR="${PA}" run "${PA}" --uninstall
check IN6 "--uninstall: stopped, saying per-agent sandboxes are removed" '[[ "${rc}" == 0 && "${out}" == *"Per-agent sandboxes are removed, with this install'"'"'s sandbox containers and networks"* ]]'
check IN6 "--uninstall: the manager and the guard are stopped, then this install's containers and networks are removed, before the stack is taken down" 'in_order "^docker stop mgr$" "^docker rm -f " "^docker network rm " "${RX_DOWN}" && in_order "^docker stop guard$" "^docker rm -f " && in_order "^docker network disconnect -f netp gw$" "^docker network rm " && in_order "^docker network disconnect -f netp eg$" "^docker network rm "'
check IN6 "--uninstall: the sweep runs before anything is removed (the overlay and MINDSTONE_AGENT_SANDBOXES=1 still there)" 'grep -qxF "rm-state: overlay=yes key=1" "${CALLS}"'
check IN6 "--uninstall: only containers and networks labeled with this install's id go; another install's stay" 'ours_gone_theirs_kept'
check IN6 "--uninstall: the project folder is untouched" '[[ "$(tree_hash "${GAME2}")" == "${game2_before}" ]]'
check IN5 "--uninstall's compose calls: compose.yml, the overlay, compose.project.yml, compose.project-caseless.yml" '[[ "$(files_order)" == "compose.yml compose.agent-sandboxes.yml compose.project.yml compose.project-caseless.yml " ]]'
check IN6 "--uninstall: .env drops the mode, COMPOSE_FILE and the verdict, keeps the install id and both groups; the overlay is gone" '! has_key "${PA}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${PA}" COMPOSE_FILE && no_verdict "${PA}" && [[ "$(value "${PA}" MINDSTONE_INSTALL_ID)" == "${PA_ID}" && -n "$(value "${PA}" MINDSTONE_DOCKER_SOCKET_GID)" && -n "$(value "${PA}" MINDSTONE_GUARD_SOCKET_GID)" && ! -e "${PA}/compose.agent-sandboxes.yml" ]]'

echo "== (C5) (G11) a shared install (SH) =="
SH="${S}/sh"
run "${SH}" --no-agent-sandboxes
check C5 "--no-agent-sandboxes on a fresh install: shared, and no engine verdict in .env" '[[ "${rc}" == 0 ]] && ! has_key "${SH}" MINDSTONE_AGENT_SANDBOXES && no_verdict "${SH}"'
run "${SH}"
check C5 "the next run of the shared install records the engine verdict (accepted)" '[[ "${rc}" == 0 ]] && ! has_key "${SH}" MINDSTONE_AGENT_SANDBOXES && verdict_is "${SH}" accepted'
check IN5 "a shared install: no compose call has the overlay, and there is none" '[[ "${rc}" == 0 ]] && called "^docker compose " && ! called "compose.agent-sandboxes.yml" && [[ ! -e "${SH}/compose.agent-sandboxes.yml" ]]'
check G11 "a shared install: G11's checker doesn't run" '[[ "${rc}" == 0 ]] && ! called "agent-sandbox-compose-rules.mjs"'
# (OVR) The same override in shared mode still works: a plain re-run of the shared install uses it.
printf '%s' "${OVR_HARMLESS}" >"${SH}/compose.override.yml"
run "${SH}"
DIAG="rc ${rc}; $(grep -E " build [|]| up -d --remove-orphans [|]" "${CALLS}" | sed 's/ | shell:.*//' | head -n 3 || true)"
check OVR "a shared install's re-run with a compose.override.yml: rc 0, the stack's build and up read the override, no overlay, no refusal" '[[ "${rc}" == 0 && "${out}" != *"${T_OVR}"* && "${out}" != *"${T_FALL}"* ]] && override_in_build_up && ! called "compose.agent-sandboxes.yml" && ! has_key "${SH}" MINDSTONE_AGENT_SANDBOXES'
DIAG=""
rm -f "${SH}/compose.override.yml"

echo "== (IN3) (C1) each engine, both ways =="
R_UNTESTED="per-agent sandboxes haven't been tested on this engine yet"
LONG_NAME="$(printf 'a%.0s' {1..64})"
CASE_DH=""; CASE_PROJECT=""; CASE_ENV=""; CASE_WSL=""
# both_ways ROW LABEL ENGINE REASON VERDICT [ARGS...]: --agent-sandboxes on SH refuses with REASON, changing nothing; a
# fresh default falls back to the shared sandbox saying REASON, with the verdict VERDICT (refused: the engine's own).
both_ways() {
  local row="$1" label="$2" engine="$3" reason="$4" verdict="$5" before f; shift 5
  [[ -z "${CASE_ENV}" ]] || env_put "${SH}" "${CASE_ENV%%=*}" "${CASE_ENV#*=}"
  before="$(file_sha "${SH}/.env")"
  WSL_DISTRO_NAME="${CASE_WSL}" DOCKER_HOST="${CASE_DH}" RUN_PROJECT="${CASE_PROJECT}" STUB_ENGINE="${engine}" run "${SH}" --agent-sandboxes "$@"
  check "${row}" "${label}: --agent-sandboxes refuses with its own reason, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"${T_REFUSE}${reason}"* && "${out}" == *"Nothing was changed."* && "$(file_sha "${SH}/.env")" == "${before}" ]] && nothing_built && no_project_words'
  [[ -z "${CASE_ENV}" ]] || env_del "${SH}" "${CASE_ENV%%=*}"
  f="${S}/f-${label}"
  if [[ -n "${CASE_ENV}" ]]; then fresh "${f}" "${CASE_ENV}"; else fresh "${f}"; fi
  WSL_DISTRO_NAME="${CASE_WSL}" DOCKER_HOST="${CASE_DH}" RUN_PROJECT="${CASE_PROJECT}" STUB_ENGINE="${engine}" run "${f}" "$@"
  check "${row}" "${label}: a fresh default falls back to the shared sandbox, saying why" '[[ "${rc}" == 0 && "${out}" == *"${T_FALL}${reason}"* && -z "$(value "${f}" MINDSTONE_AGENT_SANDBOXES)" && ! -e "${f}/compose.agent-sandboxes.yml" ]] && ! called "compose.agent-sandboxes.yml" && no_project_words && verdict_is "${f}" "${verdict}"'
}
# accepted ROW LABEL ENGINE: an engine at an edge of a rule: a fresh default sets per-agent sandboxes up.
accepted() {
  local f="${S}/f-$2"
  fresh "${f}"
  STUB_ENGINE="$3" run "${f}"
  check "$1" "$2: accepted, so a fresh default sets up per-agent sandboxes" '[[ "${rc}" == 0 && "$(value "${f}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && verdict_is "${f}" accepted'
}
for c in desktop-mac desktop-linux orbstack rancher lima colima-mac colima-profile colima-linux vm-kernel; do
  both_ways IN3 "${c}" "${c}" "${R_UNTESTED}" refused
done
both_ways IN3 rootless rootless "this is rootless Docker, which per-agent sandboxes haven't been tested on yet" refused
both_ways IN3 userns userns "Docker remaps user ids (userns-remap), which per-agent sandboxes don't support" refused
# WSL2's Docker Engine: the WSL VM's own kernel and name, so it would pass as native rootful Linux but for the WSL check.
CASE_WSL=Ubuntu
both_ways IN3 wsl native "${R_UNTESTED}" refused
# Round 2's nit 3: under WSL the engine's class is wsl2, in the refusal and in the recorded verdict.
WSL_DISTRO_NAME=Ubuntu run "${SH}" --agent-sandboxes
check IN3 "wsl: the refusal shows the engine's class as wsl2" '[[ "${rc}" != 0 && "${out}" == *"${T_REFUSE}${R_UNTESTED} (wsl2 engine, Ubuntu 24.04.1 LTS, Docker 27.3.1). Nothing was changed."* ]]'
check IN3 "wsl: the fresh default's fallback records MINDSTONE_ENGINE_CLASS=wsl2" '[[ "$(value "${S}/f-wsl" MINDSTONE_ENGINE_CLASS)" == wsl2 ]]'
CASE_WSL=""
both_ways IN3 windows windows "Docker is running windows containers (Windows containers?), and per-agent sandboxes need Linux containers" refused
both_ways IN3 unreadable unreadable "Docker's engine couldn't be described (docker info --format failed), so it can't be identified" refused
both_ways IN3 no-endpoint no-endpoint "Docker's endpoint couldn't be read (docker context inspect failed)" refused
for c in v25-old:25.0.4 v24:24.0.9 v23-old:23.0.10 v20:20.10.24; do
  both_ways IN3 "${c%%:*}" "${c%%:*}" "the engine ${c#*:} isn't 26.0 or newer, 25.0.5 or newer in the 25 series, or 23.0.11 or newer in the 23 series (24 is refused; CVE-2024-29018)" refused
done
both_ways IN3 api-low api-low "the engine serves Docker API 1.24 to 1.46, which doesn't include 1.47, the version the engine guard speaks" refused
both_ways IN3 api-high api-high "the engine serves Docker API 1.48 to 1.49, which doesn't include 1.47, the version the engine guard speaks" refused
for c in no-memory no-pids no-cpu; do both_ways IN3 "${c}" "${c}" "the engine doesn't enforce memory, process or CPU limits" refused; done
both_ways IN3 no-swap no-swap "the engine doesn't account swap (SwapLimit is false), so memory and swap can't be held equal" refused
both_ways IN3 no-seccomp no-seccomp "the engine runs containers without seccomp" refused
both_ways IN3 seccomp-unconfined seccomp-unconfined "the engine's seccomp profile is unconfined, not its built-in one" refused
CASE_ENV="MINDSTONE_SANDBOX_MEMORY=1g"
both_ways IN3 memory native "the memory rule: the workspace (1024 MB) + /tmp (512 MB) + /dev/shm (64 MB) + the exec server (256 MB) = 1856 MB, over MINDSTONE_SANDBOX_MEMORY (1024 MB)" accepted
CASE_ENV="MINDSTONE_SANDBOX_SCRATCH_SIZE=2g"
both_ways IN3 memory-project native "the memory rule for the project agent: its workspace (64 MB) + /tmp (512 MB) + /dev/shm (64 MB) + /scratch (2048 MB) + the exec server (256 MB) = 2944 MB, over MINDSTONE_SANDBOX_MEMORY (2048 MB)" accepted --project "${GAME}"
CASE_ENV=""; CASE_PROJECT="${LONG_NAME}"
both_ways IN3 d7 native "the compose project name ${LONG_NAME} is 64 characters long, and the engine guard takes one of at most 63 (MINDSTONE_PROJECT)" accepted
CASE_PROJECT=""
accepted IN3 v25-floor v25-floor
accepted IN3 v23-floor v23-floor
accepted IN3 api-edge api-edge
accepted IN3 seccomp-default seccomp-default
R_REMOTE="not through a socket on this machine: per-agent sandboxes need the engine here, at unix:///var/run/docker.sock or unix:///run/docker.sock"
CASE_DH=tcp://10.0.0.5:2376
both_ways C1 c1-tcp native "Docker's engine is reached at tcp://10.0.0.5:2376, ${R_REMOTE}" refused
CASE_DH=ssh://dev@buildhost
both_ways C1 c1-ssh native "Docker's engine is reached at ssh://dev@buildhost, ${R_REMOTE}" refused
CASE_DH=""
both_ways C1 c1-context remote-context "Docker's engine is reached at tcp://10.0.0.5:2376, ${R_REMOTE}" refused
both_ways C1 c1-other-socket other-socket "Docker's endpoint is unix:///home/dev/other.sock (a context or DOCKER_HOST pointing at another socket), not unix:///var/run/docker.sock or unix:///run/docker.sock" refused

echo "== (IN8) --project-agent on a shared install =="
before="$(file_sha "${SH}/.env")"
run "${SH}" --project "${GAME}" --project-agent coder
check IN8 "in shared mode: refused, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"--project-agent coder: it names the one agent that gets the project folder with per-agent sandboxes, and this install uses the shared sandbox"* && "$(file_sha "${SH}/.env")" == "${before}" ]] && nothing_built'

echo "== (IN7) (UP3) --agent-sandboxes on the existing shared install =="
# First with a harmless compose.override.yml: --agent-sandboxes is refused with the exact text, and the fresh-install
# state's read, which runs before the refusal, uses the gateway image the stack's own files name, never one the override
# names (G9K rule 6): no docker compose call of the run reads the override.
printf '%s' "${OVR_HARMLESS}" >"${SH}/compose.override.yml"
sh_before="$(file_sha "${SH}/.env")"
run "${SH}" --agent-sandboxes
pre_g11_override_reads() {
  awk '/^docker run .* scripts\/agent-sandbox-compose-rules\.mjs$/ { exit } /compose\.override\.yml/ && / images -q gateway/ { print }' "${CALLS}"
}
DIAG="rc ${rc}; $(pre_g11_override_reads)"
check OVR "--agent-sandboxes on an existing shared install with a compose.override.yml: refused with the exact text, .env byte for byte, nothing built" '[[ "${rc}" != 0 && "${out}" == *"${T_OVR}"* && "$(file_sha "${SH}/.env")" == "${sh_before}" ]] && nothing_built'
check G11ORDER "before the refusal, the gateway image the fresh-install state's read runs is never named by compose.override.yml: an images -q gateway read, none with the override, and no compose call reads it" '[[ -z "$(pre_g11_override_reads)" ]] && grep -q " images -q gateway" "${CALLS}" && no_override_read'
DIAG=""
rm -f "${SH}/compose.override.yml"
# Then without it: per-agent sandboxes turn on.
run "${SH}" --agent-sandboxes
check IN7 "per-agent sandboxes turn on for the existing install" '[[ "${rc}" == 0 && "$(value "${SH}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]]'
check IN7 "the shared sandbox container is stopped and removed before up" 'in_order "${RX_SRM}" "${RX_UP}"'
check UP3 "the notice names --agent-sandboxes, the engine, shell tools, Users' agents and how many Users have agents (the gateway's read)" '[[ "${out}" == *"What per-agent sandboxes change for your own agents (--agent-sandboxes):"* && "${out}" == *"Engine: native-linux engine"* && "${out}" == *"Shell tools: In the sandbox. Users'"'"' agents: on. Users with agents: 3."* ]]'
check UP3 "and nothing of --users-sandbox" '[[ "${out}" != *"--users-sandbox"* ]]'

echo "== (IN6) (C6) (C5) --no-agent-sandboxes, then a shared run with an install id (PB) =="
PB="${S}/pb"
run "${PB}"
PB_ID="$(value "${PB}" MINDSTONE_INSTALL_ID)"
check IN2 "a fresh default without a project folder: per-agent, COMPOSE_FILE is compose.yml and the overlay" '[[ "${rc}" == 0 && "$(value "${PB}" MINDSTONE_AGENT_SANDBOXES)" == 1 && "$(value "${PB}" COMPOSE_FILE)" == "compose.yml:compose.agent-sandboxes.yml" && "${PB_ID}" =~ ^[0-9a-f]{32}$ ]]'
before="$(file_sha "${PB}/.env")"
run "${PB}" --project-agent coder
check IN8 "without a project folder: refused, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"--project-agent coder: there is no project folder here, so no agent can get one."* && "$(file_sha "${PB}/.env")" == "${before}" ]] && nothing_built'
# Round 2's S2-3: --no-agent-sandboxes's early sweep removes the sandboxes and stops the guard and the manager before the
# rollback is armed, so a run that then fails (its build) says so instead of "as they were".
seed "${PB}" "${PB_ID}"
STUB_BUILD_FAILS=1 run "${PB}" --no-agent-sandboxes
DIAG="rc ${rc}; $(grep -E "as they were" <<<"${out}" | head -n 2 || true)"
check IN6 "--no-agent-sandboxes on a per-agent install whose build fails: the rollback says the sweep already removed the sandboxes and stopped the guard and the manager" '[[ "${rc}" != 0 && "${out}" == *"Nothing was stopped or started: the stack'"'"'s images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run, except that --no-agent-sandboxes already removed this install'"'"'s sandboxes and stopped the engine guard and the sandbox manager; run this again to finish."* && "$(value "${PB}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && ! has_obj container sbxp'
DIAG=""
guard_gid_pb="$(value "${PB}" MINDSTONE_GUARD_SOCKET_GID)"; socket_gid_pb="$(value "${PB}" MINDSTONE_DOCKER_SOCKET_GID)"
seed "${PB}" "${PB_ID}"
# (OVR) With a compose.override.yml in the folder: --no-agent-sandboxes isn't refused, and that run reads it.
printf '%s' "${OVR_HARMLESS}" >"${PB}/compose.override.yml"
STUB_WATCH_DIR="${PB}" run "${PB}" --no-agent-sandboxes
DIAG="rc ${rc}; $(files_order)"
check OVR "--no-agent-sandboxes with a compose.override.yml on a per-agent install: back to shared (the sweep ran), and every compose call reads compose.yml then the override, no overlay" '[[ "${rc}" == 0 && "${out}" != *"${T_OVR}"* && "$(files_order)" == "compose.yml compose.override.yml " ]] && grep -qxF "rm-state: overlay=yes key=1" "${CALLS}" && ! has_key "${PB}" MINDSTONE_AGENT_SANDBOXES'
DIAG=""
check IN6 "--no-agent-sandboxes: the sweep runs before anything is removed (the overlay and MINDSTONE_AGENT_SANDBOXES=1 still there)" 'grep -qxF "rm-state: overlay=yes key=1" "${CALLS}"'
check IN6 "--no-agent-sandboxes: the manager and the guard are stopped, then this install's containers and networks are removed, before up" '[[ "${rc}" == 0 ]] && in_order "^docker stop mgr$" "^docker rm -f " "^docker network rm " "${RX_UP}" && in_order "^docker stop guard$" "^docker rm -f " && in_order "^docker network disconnect -f netp gw$" "^docker network rm "'
check IN6 "--no-agent-sandboxes: only this install's labeled containers and networks go; another install's stay" 'ours_gone_theirs_kept'
check C6 "--no-agent-sandboxes: .env drops the mode, COMPOSE_FILE and the verdict, keeps the install id and both groups" '! has_key "${PB}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${PB}" COMPOSE_FILE && no_verdict "${PB}" && [[ "$(value "${PB}" MINDSTONE_INSTALL_ID)" == "${PB_ID}" && "$(value "${PB}" MINDSTONE_GUARD_SOCKET_GID)" == "${guard_gid_pb}" && "$(value "${PB}" MINDSTONE_DOCKER_SOCKET_GID)" == "${socket_gid_pb}" ]]'
check C6 "--no-agent-sandboxes: the overlay is gone, no compose call names it, and the summary says they are removed" '[[ ! -e "${PB}/compose.agent-sandboxes.yml" && "${out##*MindStone is running.}" == *"Per-agent sandboxes: removed (--no-agent-sandboxes)"* ]] && ! called "compose.agent-sandboxes.yml"'
rm -f "${PB}/compose.override.yml"
seed "${PB}" "${PB_ID}"
run "${PB}"
check IN6 "a shared run with an install id: the sweep runs (the manager and the guard first), before up" '[[ "${rc}" == 0 ]] && in_order "^docker stop mgr$" "^docker rm -f " "^docker network rm " "${RX_UP}"'
check IN6 "a shared run with an install id: only this install's labeled containers and networks go" 'ours_gone_theirs_kept'
check C5 "after --no-agent-sandboxes, the next run writes the engine verdict again" '[[ "${rc}" == 0 ]] && ! has_key "${PB}" MINDSTONE_AGENT_SANDBOXES && verdict_is "${PB}" accepted'

echo "== (IN6) the sweep's own failures =="
# An install id that isn't 32 lower-case hex: its label finds none of this install's sandboxes, so the sweep fails,
# naming MINDSTONE_INSTALL_ID, before anything is stopped or removed.
BADID="${S}/badid"
fresh "${BADID}" "MINDSTONE_INSTALL_ID=not-a-hex-id" "COMPOSE_PROJECT_NAME=ms-badid"
cp "${ROOT}/deploy/docker/compose.yml" "${BADID}/compose.yml"
seed "${BADID}" "${OTHER_ID}"
run "${BADID}" --uninstall
DIAG="rc ${rc}; $(tail -n 3 <<<"${out}")"
check IN6 "an install id that isn't 32 lower-case hex: --uninstall fails naming MINDSTONE_INSTALL_ID, before anything is stopped or removed" '[[ "${rc}" != 0 && "${out}" == *"MINDSTONE_INSTALL_ID in ${BADID}/.env (not-a-hex-id) isn'"'"'t 32 lower-case hex characters"* ]] && ! called "^docker stop " && ! called "^docker rm " && ! called "${RX_DOWN}"'
DIAG=""
# The sweep's re-list of this install's containers fails: never read as "nothing left".
seed "${PB}" "${PB_ID}"
STUB_RELIST_FAIL=1 run "${PB}" --uninstall
DIAG="rc ${rc}; $(tail -n 3 <<<"${out}")"
check IN6 "the sweep's re-list of this install's containers fails: --uninstall fails, saying they couldn't be listed again, before the stack is taken down" '[[ "${rc}" != 0 && "${out}" == *"(the containers couldn'"'"'t be listed again)"* ]] && ! called "${RX_DOWN}"'
DIAG=""

echo "== (C3) (IN5) the printed commands, and a compose.override.yml added later (PC) =="
PC="${S}/pc"
run "${PC}"
out_pc="${out}"
# The summary's Customise lines, word for word (install-stack.sh's summary heredoc): the shared line, then, in per-agent
# mode only, the three that say compose.override.yml isn't used.
T_CUSTOMISE="  Customise:  put your changes in ${PC}/compose.override.yml (never overwritten)"
T_CUSTOMISE_PA="  Customise:  with per-agent sandboxes, compose.override.yml isn't used: the installer refuses"$'\n'"              to run while one exists. Change settings with the installer's options, or keep"$'\n'"              an override with the shared sandbox (--no-agent-sandboxes)."
DIAG="$(grep -A3 -F "Customise:" <<<"${out}" || true)"
check C3 "the per-agent summary's Customise lines say compose.override.yml isn't used with per-agent sandboxes, word for word" '[[ "${rc}" == 0 && "${out##*MindStone is running.}" == *"${T_CUSTOMISE_PA}"* ]]'
DIAG=""
# resolved CMD: CMD as printed, its docker compose action replaced by config --format json, run through the real docker
# compose with a clean environment; sets cfg (compose's output), cerr (its stderr), crc and ran (the command run).
resolved() {
  local cmd="$1"
  cmd="${cmd%%&& docker compose *}&& docker compose config --format json"
  ran="${cmd}"
  crc=0; cfg="$(cd / && env -i PATH="${ORIG_PATH}" HOME="${REAL_HOME}" bash -c "${cmd}" 2>"${TMP_DIR}/c3.err")" || crc=$?
  cerr="$(cat "${TMP_DIR}/c3.err" 2>/dev/null || true)"
}
# stack_why per-agent|shared: why cfg isn't that stack, or nothing. The JSON is parsed (python3), so neither its
# indentation nor an environment written as a list or a map matters. Compose may list a service whose profile is off
# (some versions do): the shared sandbox then counts as inactive only while it has the shared-sandbox profile.
stack_why() {
  MODE="$1" python3 -c '
import json, os, sys
try:
    c = json.loads(sys.stdin.read())
except Exception as e:
    print("the output is not JSON (%s)" % str(e)[:80])
    sys.exit(0)
s = c.get("services") or {}
why = []
sb = s.get("sandbox")
active = sb is not None and "shared-sandbox" not in (sb.get("profiles") or [])
if os.environ["MODE"] == "per-agent":
    why += ["no %s service" % n for n in ("sandbox-guard", "sandbox-manager") if n not in s]
    if active: why.append("an active sandbox service (profiles %r)" % (sb.get("profiles"),))
    env = (s.get("gateway") or {}).get("environment") or {}
    if isinstance(env, list): env = dict(x.split("=", 1) for x in env if "=" in x)
    if env.get("MINDSTONE_SANDBOX_MANAGER_URL") != "http://sandbox-manager:8091": why.append("the gateway MINDSTONE_SANDBOX_MANAGER_URL is %r" % (env.get("MINDSTONE_SANDBOX_MANAGER_URL"),))
else:
    if not active: why.append("no active sandbox service")
    if "sandbox-guard" in s: why.append("a sandbox-guard service")
print("; ".join(why))
' <<<"${cfg}"
}
per_agent_config() { [[ "${crc}" == 0 && -z "$(stack_why per-agent)" ]]; }
# What a C3 row prints when it fails: the command, compose's exit code, why, and the first lines of its stderr and output.
c3_diag() { DIAG="ran: ${ran}"$'\n'"exit ${crc}; why: $(stack_why "$1")"$'\n'"stderr: $(head -n 5 <<<"${cerr}")"$'\n'"output: $(head -n 12 <<<"${cfg}")"; }
MANAGE="$(grep -E '^  (Status|Logs|CLI|Stop|Start): +cd "' <<<"${out_pc}" || true)"
check C3 "the summary prints the Status, Logs, CLI, Stop and Start commands, each cd-ing into the install folder" '[[ "$(grep -c . <<<"${MANAGE}")" == 5 ]] && ! grep -vqF "cd \"${PC}\" && docker compose " <<<"${MANAGE}"'
if [[ -n "${REAL_COMPOSE}" ]]; then
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    label="$(sed -E 's/^  ([A-Za-z]+):.*/\1/' <<<"${line}")"
    resolved "$(sed -E 's/^  [A-Za-z]+: +//' <<<"${line}")"
    c3_diag per-agent
    check C3 "the printed ${label} command, run as printed with config --format json: sandbox-guard and sandbox-manager, no active sandbox, the gateway's manager URL" 'per_agent_config'
    DIAG=""
  done <<<"${MANAGE}"
else
  no_compose C3 "the printed Manage commands, run through docker compose config"
fi
START="$(sed -nE 's/^  Start: +//p' <<<"${out_pc}" | head -n 1)"
printf 'services:\n  gateway:\n    labels:\n      com.example.smoke: override-c3\n' >"${PC}/compose.override.yml" 2>/dev/null || true
if [[ -n "${REAL_COMPOSE}" ]]; then
  resolved "${START}"
  c3_diag per-agent
  check C3 "a compose.override.yml added after the install isn't read by the printed Start command yet" '[[ "${crc}" == 0 && "${cfg}" != *"override-c3"* ]]'
  DIAG=""
else
  no_compose C3 "a compose.override.yml added later, before the next run"
fi
# (OVR) The installer's next run, with that compose.override.yml (added after the install) in the folder: refused with the
# exact text, changing nothing; then the override is removed.
pc_before="$(file_sha "${PC}/.env")"
run "${PC}"
DIAG="rc ${rc}; $(tail -n 3 <<<"${out}")"
check OVR "the installer's next run with a compose.override.yml added after the install: refused with the exact text, .env (and COMPOSE_FILE) byte for byte, nothing built, no compose call reads the override" '[[ "${rc}" != 0 && "${out}" == *"${T_OVR}"* && "$(file_sha "${PC}/.env")" == "${pc_before}" && "$(value "${PC}" COMPOSE_FILE)" == "compose.yml:compose.agent-sandboxes.yml" ]] && nothing_built && no_override_read'
DIAG=""
rm -f "${PC}/compose.override.yml"
run "${PC}"
# (6) Nothing is built, pulled or run before G11 passes: the gateway's build from the stack's own files (compose.yml
# then the overlay; a per-agent run has no compose.override.yml), G11's two reads, the checker, and only then the
# stack's own build (every service) or its up, whichever comes first.
g11_order() {
  awk '
    !gw && /compose\.yml -f [^ ]*\/compose\.agent-sandboxes\.yml build gateway [|]/ { gw = NR }
    / --profile ollama .*config --format json --no-env-resolution/ { if (!r1) r1 = NR; else if (!r2) r2 = NR }
    !chk && /^docker run .* scripts\/agent-sandbox-compose-rules\.mjs$/ { chk = NR }
    !first && /^docker compose / && (/ build [|] shell:/ || / up -d /) { first = NR }
    END { printf "gateway build %d, reads %d and %d, checker %d, first stack build or up %d\n", gw, r1, r2, chk, first; exit !(gw && r1 && r2 && chk && first && gw < r1 && r1 < r2 && r2 < chk && chk < first) }' "${CALLS}"
}
# (6) A static row, for the reads on paths the stub runs don't reach (--users-agents on an existing install): in main,
# every read before G11's call that resolves the gateway image (users_agents_state, gateway_config_state,
# gateway_read_image) does so without this run's compose.override.yml (DC_NO_OVERRIDE), so nothing it names runs first.
pre_g11_reads() { # prints "<with> <without>": how many such calls carry DC_NO_OVERRIDE, and how many don't
  awk '/^main\(\) \{/ { m = 1 } m && /^ +agent_compose_check( |$)/ { exit }
    m && /\$\((DC_NO_OVERRIDE=[^ ]+ )?(users_agents_state|gateway_config_state|gateway_read_image)\)/ { if (/DC_NO_OVERRIDE=/) w++; else wo++ }
    END { print w + 0, wo + 0 }' "${INSTALLER}"
}
DIAG="pre-G11 reads with and without DC_NO_OVERRIDE: $(pre_g11_reads)"
check G11ORDER "every read in main before G11 that resolves the gateway image does it without compose.override.yml (static: 5 or more with DC_NO_OVERRIDE, none without)" 'read -r with without <<<"$(pre_g11_reads)"; [[ "${with}" -ge 5 && "${without}" == 0 ]]'
DIAG=""
DIAG="rc ${rc}; $(g11_order || true)"
check G11ORDER "without compose.override.yml (a per-agent run has none): the gateway's build from the stack's own files, G11's two reads, the checker, and only then the stack's build and up" '[[ "${rc}" == 0 ]] && g11_order >/dev/null'
DIAG=""
# G11's reads, read inside the row's condition (a run where G11 never read the stack fails the row by name); DIAG reads
# them again only to print them.
g11_reads() { grep -- " --profile ollama .*config --format json --no-env-resolution" "${CALLS}" | sed 's/ | shell:.*//'; }
DIAG="$(g11_reads || true)"
check G11BASE "G11 reads the stack twice, with and without compose.override.yml; a per-agent run has none, so both reads name the same files, compose.yml then the overlay" 'G11_READS="$(g11_reads)"; [[ "$(grep -c . <<<"${G11_READS}")" == 2 && "$(sed -n 1p <<<"${G11_READS}")" == "$(sed -n 2p <<<"${G11_READS}")" ]] && sed -n 1p <<<"${G11_READS}" | grep -q "/compose.yml -f [^ ]*/compose.agent-sandboxes.yml " && ! grep -q "compose.override.yml" <<<"${G11_READS}"'
DIAG=""
run "${PC}" --uninstall
AGAIN="$(sed -nE 's/^Start it again: +//p' <<<"${out}" | head -n 1)"
check C3 "--uninstall prints Start it again, cd-ing into the install folder" '[[ "${rc}" == 0 && "${AGAIN}" == "cd \"${PC}\" && docker compose up -d" ]]'
if [[ -n "${REAL_COMPOSE}" ]]; then
  resolved "${AGAIN}"
  c3_diag shared
  check C3 "after --uninstall, Start it again starts the shared stack: an active sandbox, no sandbox-guard" '[[ "${crc}" == 0 && -z "$(stack_why shared)" ]]'
  DIAG=""
else
  no_compose C3 "Start it again after --uninstall"
fi

echo "== (OVR) (IN5) (C3) a compose.override.yml already in a fresh folder (FO, PD) =="
# A fresh install's default with an override there: the shared sandbox instead, with the exact warning, keeping it.
FO="${S}/fo"
fresh_override "${FO}"
run "${FO}"
DIAG="rc ${rc}; $(grep -F "Per-agent sandboxes" <<<"${out}" | head -n 3 || true)"$'\n'"files: $(files_order)"
check OVR "a fresh install's default with a compose.override.yml already there: the shared sandbox, with the exact warning, the override in every compose call, MINDSTONE_AGENT_SANDBOXES not written" '[[ "${rc}" == 0 && "${out}" == *"${T_FALL}${T_OVR_REASON} (${T_NATIVE_SHOWN})."* && "${out}" != *"${T_OVR}"* && "$(files_order)" == "compose.yml compose.override.yml " && ! -e "${FO}/compose.agent-sandboxes.yml" ]] && ! has_key "${FO}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${FO}" MINDSTONE_AGENT_SANDBOXES_FRESH && ! called "compose.agent-sandboxes.yml" && override_in_build_up && verdict_is "${FO}" accepted'
DIAG=""
# --no-agent-sandboxes with an override on a fresh folder: compose.yml then the override in every compose call.
PD="${S}/pd"
fresh_override "${PD}"
run "${PD}" --no-agent-sandboxes
out_pd="${out}"
DIAG="rc ${rc}; files: $(files_order)"
check IN5 "shared mode (--no-agent-sandboxes) with compose.override.yml: every compose call reads compose.yml then the override, and no overlay" '[[ "${rc}" == 0 && "$(files_order)" == "compose.yml compose.override.yml " && ! -e "${PD}/compose.agent-sandboxes.yml" ]] && ! called "compose.agent-sandboxes.yml" && override_in_build_up'
T_CUSTOMISE_SHARED="  Customise:  put your changes in ${PD}/compose.override.yml (never overwritten)"$'\n'
DIAG="$(grep -A3 -F "Customise:" <<<"${out_pd}" || true)"
check C3 "the shared summary's Customise line, word for word, without the per-agent lines" '[[ "${out_pd##*MindStone is running.}" == *"${T_CUSTOMISE_SHARED}"* && "${out_pd}" != *"With per-agent sandboxes, compose.override.yml isn'"'"'t used"* ]]'
DIAG=""

echo "== (C4) a fresh install's recorded decision =="
C4A="${S}/c4a"
STUB_APPLY_FAILS=1 run "${C4A}" --users-agents on
out_c4a="${out}"
check C4 "a fresh per-agent run stopped after the build (the Users' agents step failed): .env is put back with the decision recorded, per-agent" '[[ "${rc}" != 0 && "$(value "${C4A}" MINDSTONE_AGENT_SANDBOXES_FRESH)" == per-agent ]] && ! has_key "${C4A}" MINDSTONE_AGENT_SANDBOXES'
check C4 "and the gateway's volume now holds a config" '[[ -f "${VOLROOT}/ms-c4a_gateway-runtime/data/config.json" ]]'
# That stop is after the build, so the images' rollback (rollback_refused_build) runs and says so, with the kept record.
DIAG="$(grep -E "as they were|couldn't be (put back|taken off)" <<<"${out_c4a}" | head -n 4 || true)"
check C4 "the failed run's message says .env is as it was except the kept per-agent decision" '[[ "${out_c4a}" == *"Nothing was stopped or started: the stack'"'"'s images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run (except MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent, kept in .env so the next run sets up the same)."* ]]'
DIAG=""
run "${C4A}"
check C4 "the re-run is per-agent, not shared, though the volume now exists" '[[ "${rc}" == 0 && "$(value "${C4A}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && called "/compose.agent-sandboxes.yml "'
check C4 "and the record is removed once the install completes" '! has_key "${C4A}" MINDSTONE_AGENT_SANDBOXES_FRESH'
# The explicit --no-agent-sandboxes on a fresh install is a decision too (the review's C4 finding): recorded as shared.
C4N="${S}/c4n"
STUB_APPLY_FAILS=1 run "${C4N}" --no-agent-sandboxes --users-agents on
DIAG="$(grep -E "as they were" <<<"${out}" | head -n 2 || true)"
check C4 "a fresh run that stops with --no-agent-sandboxes records shared, the flag's decision, and says so" '[[ "${rc}" != 0 && "$(value "${C4N}" MINDSTONE_AGENT_SANDBOXES_FRESH)" == shared && "${out}" == *"as they were before this run (except MINDSTONE_AGENT_SANDBOXES_FRESH=shared, kept in .env so the next run sets up the same)."* ]]'
DIAG=""
C4S="${S}/c4s"
STUB_BUILD_FAILS=1 run "${C4S}" --no-agent-sandboxes
c4s_rc="${rc}"; c4s_fresh="$(value "${C4S}" MINDSTONE_AGENT_SANDBOXES_FRESH)"
run "${C4S}"
DIAG="first run: rc ${c4s_rc}, record ${c4s_fresh:-none}; re-run: rc ${rc}"
check C4 "a fresh --no-agent-sandboxes run that fails at the build, before the gateway has a config, then a re-run with no flag: still shared (no overlay, no guard)" '[[ "${c4s_rc}" != 0 && "${c4s_fresh}" == shared && "${rc}" == 0 && ! -e "${C4S}/compose.agent-sandboxes.yml" ]] && ! has_key "${C4S}" MINDSTONE_AGENT_SANDBOXES && ! called "compose.agent-sandboxes.yml" && ! called "${RX_RECREATE}" && ! has_key "${C4S}" MINDSTONE_AGENT_SANDBOXES_FRESH'
DIAG=""
# A fallback is no decision: a fresh run that falls back (an untested engine) and fails records nothing, so the next run
# on an accepted engine, the gateway's volume still without a config, sets per-agent sandboxes up.
C4F="${S}/c4f"
STUB_ENGINE=desktop-linux STUB_BUILD_FAILS=1 run "${C4F}"
c4f_rc="${rc}"; c4f_fresh="$(value "${C4F}" MINDSTONE_AGENT_SANDBOXES_FRESH)"
run "${C4F}"
DIAG="first run: rc ${c4f_rc}, record ${c4f_fresh:-none}; re-run: rc ${rc}"
check C4 "a fresh run that falls back (an untested engine) and fails at the build records nothing, so the next run on an accepted engine is per-agent" '[[ "${c4f_rc}" != 0 && -z "${c4f_fresh}" && "${rc}" == 0 && "$(value "${C4F}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]]'
DIAG=""
# A fallback also clears an earlier per-agent record (the engine changed since): the next run decides again.
C4C="${S}/c4c"
fresh "${C4C}" "MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent"
STUB_ENGINE=desktop-linux STUB_APPLY_FAILS=1 run "${C4C}" --users-agents on
c4c_rc="${rc}"; c4c_fresh="$(value "${C4C}" MINDSTONE_AGENT_SANDBOXES_FRESH)"
run "${C4C}"
DIAG="first run: rc ${c4c_rc}, record ${c4c_fresh:-none}; re-run: rc ${rc}, MINDSTONE_AGENT_SANDBOXES=$(value "${C4C}" MINDSTONE_AGENT_SANDBOXES)"
check C4 "a fresh run that falls back (an untested engine) clears an earlier per-agent record, even when it stops and .env is put back, and the next run isn't per-agent" '[[ "${c4c_rc}" != 0 && -z "${c4c_fresh}" && "${rc}" == 0 ]] && ! has_key "${C4C}" MINDSTONE_AGENT_SANDBOXES && ! called "compose.agent-sandboxes.yml"'
DIAG=""
C4U="${S}/c4u"
mkdir -p "${VOLROOT}/ms-c4u_gateway-runtime/data"; echo '{}' >"${VOLROOT}/ms-c4u_gateway-runtime/data/config.json"
run "${C4U}"
check C4 "an unknown fresh state (a volume and no gateway image to read it with): shared, with the reason printed" '[[ "${rc}" == 0 && "${out}" == *"${T_FALL}whether this is a fresh install couldn'"'"'t be read from the gateway'"'"'s volume (ms-c4u_gateway-runtime"* ]] && ! has_key "${C4U}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${C4U}" MINDSTONE_AGENT_SANDBOXES_FRESH'

# Round 2's nit 1: --no-agent-sandboxes on an unknown fresh state is the flag's decision too, recorded as shared.
C4K="${S}/c4k"
mkdir -p "${VOLROOT}/ms-c4k_gateway-runtime/data"; echo '{}' >"${VOLROOT}/ms-c4k_gateway-runtime/data/config.json"
STUB_BUILD_FAILS=1 run "${C4K}" --no-agent-sandboxes
DIAG="rc ${rc}; record $(value "${C4K}" MINDSTONE_AGENT_SANDBOXES_FRESH); $(grep -E "as they were" <<<"${out}" | head -n 2 || true)"
check C4 "an unknown fresh state with --no-agent-sandboxes, a run that fails at the build: the flag's decision is recorded as shared, and said" '[[ "${rc}" != 0 && "$(value "${C4K}" MINDSTONE_AGENT_SANDBOXES_FRESH)" == shared && "${out}" == *"(except MINDSTONE_AGENT_SANDBOXES_FRESH=shared, kept in .env so the next run sets up the same)."* ]]'
DIAG=""

echo "== (IN4) the endpoint's other socket path =="
if [[ -n "${ALT_SOCK}" ]]; then
  ALT="${S}/alt"
  STUB_ENGINE=native-alt run "${ALT}"
  check IN4 "an endpoint at ${ALT_SOCK}: .env has that socket and stat's gid for it" '[[ "${rc}" == 0 && "$(value "${ALT}" MINDSTONE_DOCKER_SOCKET)" == "${ALT_SOCK}" && "$(value "${ALT}" MINDSTONE_DOCKER_SOCKET_GID)" == "$(gid_of "${ALT_SOCK}")" ]] && grep -qxF "stat -L -c %g ${ALT_SOCK}" "${CALLS}"'
else
  skip IN4 "an endpoint at the other socket path" "only ${SOCK} is a socket here"
fi

completed=1
if [[ "${FAILED}" -gt 0 ]]; then echo "Agent sandbox install smoke failed: ${FAILED} check(s) failed, ${PASSED} passed, ${SKIPPED} skipped."; exit 1; fi
echo "Agent sandbox install smoke passed: ${PASSED} checks, ${SKIPPED} skipped."
