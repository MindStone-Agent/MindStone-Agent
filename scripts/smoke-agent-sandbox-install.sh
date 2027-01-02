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
#   (C1)  a non-local endpoint (DOCKER_HOST tcp:// and ssh://, a context elsewhere, a context at another socket), both ways
#   (IN4) the socket and its group come from stat of the endpoint's own socket
#   (IN5) every compose call: compose.yml, compose.override.yml, the overlay, compose.project.yml,
#         compose.project-caseless.yml, in that order; the overlay only in per-agent mode; COMPOSE_FILE the same list
#   (IN6) --uninstall: the labeled sweep first (the manager and the guard stopped, this install's containers and
#         networks removed, another install's left), the project folder untouched; the same for --no-agent-sandboxes
#         and for a shared run that has an install id
#   (IN7) after the build the guard and the manager are force-recreated; the sandbox image is built with the
#         shared-sandbox profile; turning per-agent on for an existing install removes the shared sandbox
#   (IN8) --project-agent: the id rule, stored, default "default", refused with --no-project, without a project, in
#         shared mode and with --uninstall; the default agent's alias is kept as default, with its log line (A1)
#   (C2)  G11's checker: gateway.env's and console.env's values never reach its stdin; an interpolated .env value reaches
#         only its stdin (never its output, the installer's output, or a file in the install folder or TMPDIR); it runs
#         with --rm -i, --network none and --read-only, with no mount, env file or -e
#   (G11) an override that breaks G9 refuses before up, naming the service and the rule; a checker with no answer, or
#         one that exits non-zero, fails closed; only in per-agent mode
#   (G5)  the guard socket's folder owned by another uid, or with another mode, or unreadable, fails the run and stops
#         the guard and the manager; 65534 with 0711 or 0750 passes
#   (D4)  option (b): a change of any approval key stops the manager and the guard, disconnects the gateway and egress
#         from the old project sandbox's network, removes the sandbox then its network, then up; a "none" sandbox and
#         another install's stay; no change, no removal
#   (C3)  the printed Manage commands (and --uninstall's "Start it again"), run as printed with `config --format json`
#         through the real docker compose; the summary says a later compose.override.yml counts from the next run
#   (C4)  a fresh per-agent run stopped after its decision is recorded runs per-agent again; an unknown fresh state is
#         shared, saying why; the record goes once an install completes
#   (C5)  the engine verdict in both modes; --no-agent-sandboxes removes it and the next run writes it again
#   (E)   the stack's variables exported in the shell never reach docker compose
#   (UP3) the notice: what changes, the engine, Users with agents, shell tools and Users' agents; no --users-sandbox
#   (D6)  the bash copy of the version floor equals sandbox/control/guard.mjs's MIN_VERSIONS
#   (UPD) the installer run as the host updater runs it keeps per-agent mode; the updater's backup copies the overlay
# The engine's socket must exist here (/var/run/docker.sock or /run/docker.sock: the installer tests it with -S); its
# group is stat's stand-in answer. C3 needs the real docker compose (no daemon): without it its rows are printed as
# skipped and counted. INSTALLER and UPDATER run other copies (the mutation check does). The folders are under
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
check() {
  if eval "$3"; then echo "ok $1 $2"; PASSED=$((PASSED + 1)); return 0; fi
  echo "FAIL $1 $2"
  FAILED=$((FAILED + 1))
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then printf '%s\n' "${out:-}" | tail -n 8; fi
}
skip() { echo "skip $1 $2 ($3)"; SKIPPED=$((SKIPPED + 1)); }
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
export CALLS ENGINES FAKE_OWNERS FAKE_FS FAKE_ATTRS FAKE_GIDS ACCOUNTS REAL_GIT VOLROOT IMAGES OBJS STATE CAPTURE STACKANS RULES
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
# interpolates), gateway.env's and console.env's values only when env files are resolved, and a console that binds the
# Docker socket when compose.override.yml says so.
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
config_json() { # DIR PROJECT RESOLVE OVERLAY
  local dir="$1" p="$2" envg="{}" envc="{}" volc="" sock up
  if [[ "$3" == 1 ]]; then envg="$(envobj "${dir}/gateway.env")"; envc="$(envobj "${dir}/console.env")"; fi
  if [[ -f "${dir}/compose.override.yml" ]] && grep -q '/var/run/docker.sock' "${dir}/compose.override.yml"; then
    volc='{"type": "bind", "source": "/var/run/docker.sock", "target": "/var/run/docker.sock"}'
  fi
  sock="$(env_value "${dir}/.env" MINDSTONE_DOCKER_SOCKET)"; sock="${sock:-/var/run/docker.sock}"
  up="$(env_value "${dir}/.env" MINDSTONE_EGRESS_UPSTREAM)"
  printf '{\n  "name": "%s",\n  "services": {\n' "$(jesc "${p}")"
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
  ps) shift; parse "$@"; objects container "${ALL}" "${FMT}" ${FILTERS[@]+"${FILTERS[@]}"}; exit 0 ;;
  stop) shift; for id in "$@"; do awk -v i="${id}" '$1 == "container" && $2 == i { $3 = "exited" } { print }' "${OBJS}" >"${OBJS}.new" && mv -f "${OBJS}.new" "${OBJS}"; done; exit 0 ;;
  rm)
    shift; [[ "${1:-}" != -f ]] || shift
    # STUB_WATCH_DIR: what that install folder holds as the sweep removes this install's containers.
    if [[ -n "${STUB_WATCH_DIR:-}" ]]; then
      echo "rm-state: overlay=$([[ -f "${STUB_WATCH_DIR}/compose.agent-sandboxes.yml" ]] && echo yes || echo no) key=$(env_value "${STUB_WATCH_DIR}/.env" MINDSTONE_AGENT_SANDBOXES)" >>"${CALLS}"
    fi
    for id in "$@"; do forget container "${id}"; done; exit 0 ;;
  run)
    # G11's checker: its arguments and stdin kept; the real rules module, or STUB_G11's answer.
    if [[ " $* " == *" scripts/agent-sandbox-compose-rules.mjs "* ]]; then
      printf '%s\n' "$@" >"${CAPTURE}/g11.argv"
      cat >"${CAPTURE}/g11.stdin"
      case "${STUB_G11:-real}" in
        empty) : >"${CAPTURE}/g11.out"; exit 0 ;;
        junk) echo "node: internal error" | tee "${CAPTURE}/g11.out"; exit 1 ;;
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
case "$*" in
  *" config --profiles") printf 'ollama\nshared-sandbox\n' ;;
  *" config --images "*) case "${!#}" in sandbox-guard | sandbox-manager) echo "${project}-sandbox-control" ;; *) echo "${project}-${!#}" ;; esac ;;
  *" config "*) config_json "${dir}" "${project}" "${resolve}" "${overlay}" ;;
  *" build" | *" build sandbox")
    for n in gateway sandbox egress console sandbox-control; do printf 'sha256:%s-%s%s' "${n}" "${RANDOM}" "${RANDOM}" >"$(img "${project}-${n}")"; done ;;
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
if [[ "${1:-} ${2:-}" == "-c %g" ]]; then
  gid="$(awk -F'\t' -v p="${last}" '$1 == p { print $2; exit }' "${FAKE_GIDS}")"
  if [[ -n "${gid}" ]]; then echo "stat -c %g ${last}" >>"${CALLS}"; echo "${gid}"; exit 0; fi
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
  STUB_ENGINE STUB_G11 STUB_G5 STUB_APPLY_FAILS STUB_WATCH_DIR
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
# The -f files of every compose call, one line per distinct order.
files_order() { grep "^docker compose --project-directory " "${CALLS}" | sed 's/ | shell:.*//' | while IFS= read -r line; do
  printf '%s\n' "$(grep -o -- "-f [^ ]*" <<<"${line}" | sed 's/^-f //' | xargs -n1 basename | tr '\n' ' ')"; done | sort -u; }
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
RX_UP=' up -d --remove-orphans [|] shell:'
RX_RECREATE=' up -d --no-deps --force-recreate sandbox-guard sandbox-manager [|] shell:'
RX_BUILD=' build [|] shell:'
RX_SBUILD=' --profile shared-sandbox build sandbox [|] shell:'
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
check IN4 "the engine socket's gid in .env is stat's answer for it" '[[ "$(value "${PA}" MINDSTONE_DOCKER_SOCKET_GID)" == "$(gid_of "${SOCK}")" ]] && grep -qxF "stat -c %g ${SOCK}" "${CALLS}"'
check IN5 "every compose call: compose.yml, the overlay, then compose.project.yml" '[[ "$(files_order)" == "compose.yml compose.agent-sandboxes.yml compose.project.yml " ]]'
check IN5 "COMPOSE_FILE in .env lists the same files in the same order" '[[ "$(value "${PA}" COMPOSE_FILE)" == "compose.yml:compose.agent-sandboxes.yml:compose.project.yml" ]]'
check IN7 "the sandbox image is built with the shared-sandbox profile, after the stack's build and before up" 'in_order "${RX_BUILD}" "${RX_SBUILD}" "${RX_UP}"'
check IN7 "after up, the guard and the manager are force-recreated, then G5 reads the guard socket's folder" 'in_order "${RX_BUILD}" "${RX_UP}" "${RX_RECREATE}" "${RX_G5}"'
check G11 "the compose files are checked (G11) after the sandbox image's build and before up" 'in_order "${RX_SBUILD}" "${RX_G11}" "${RX_UP}" && [[ "${out}" == *"keep the engine guard'"'"'s boundary (G11)"* ]]'
argv=" $(tr '\n' ' ' 2>/dev/null <"${CAPTURE}/g11.argv" || true)"
check C2 "the checker runs as docker run --rm -i, --network none, --read-only, with no mount, env file or -e" '[[ "${argv}" == " run --rm -i "* && "${argv}" == *" --network none "* && "${argv}" == *" --read-only "* && "${argv}" != *" -v "* && "${argv}" != *" --volume"* && "${argv}" != *" --mount"* && "${argv}" != *" --env-file"* && "${argv}" != *" -e "* && "${argv}" != *" --env "* ]]'
check IN8 "with a project folder and no --project-agent, the project agent is default" '[[ "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == default && "${out}" == *"the project folder goes to default only"* ]]'
check UP3 "a fresh default says what per-agent sandboxes change, before the build" 'pre="${out%%Building and starting the stack*}"; [[ "${pre}" == *"What per-agent sandboxes change for your own agents (on by default for a fresh install on this engine; --no-agent-sandboxes keeps the shared sandbox):"* && "${pre}" == *"Engine: native-linux engine, Ubuntu 24.04.1 LTS, Docker 27.3.1. The engine guard runs as uid 65534 (not root), in the Docker socket'"'"'s group ($(gid_of "${SOCK}"))."* ]]'
check C4 "the fresh install's recorded decision is gone once the install completes" '! has_key "${PA}" MINDSTONE_AGENT_SANDBOXES_FRESH'

echo "== (IN2) (E) (C2) (D4) a re-run with the stack's variables in the shell and sentinels in the env files =="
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
  MINDSTONE_PROJECT_AGENT=evil MINDSTONE_ENGINE_CLASS=native-linux MINDSTONE_ENGINE_VERDICT=accepted run "${PA}"
check IN2 "a re-run keeps the per-agent keys as they were" '[[ "${rc}" == 0 && "$(kept_keys "${PA}")" == "${kept_before}" ]]'
check E "the stack's variables exported in the shell never reach docker compose (dc unsets each)" '[[ "${rc}" == 0 && "$(grep -c "^docker compose --project-directory " "${CALLS}")" -ge 5 ]] && ! grep "^docker compose --project-directory " "${CALLS}" | grep -qv "[|] shell:$"'
check E "and .env keeps its own values (the install id, the project agent, the groups)" '[[ "$(value "${PA}" MINDSTONE_INSTALL_ID)" == "${PA_ID}" && "$(value "${PA}" MINDSTONE_PROJECT_AGENT)" == default && "$(value "${PA}" MINDSTONE_GUARD_SOCKET_GID)" == 10403 ]]'
check IN5 "a re-run: every compose call, the same files in the same order" '[[ "$(files_order)" == "compose.yml compose.agent-sandboxes.yml compose.project.yml " ]]'
check C2 "gateway.env's and console.env's values never reach the checker's stdin" '[[ -s "${CAPTURE}/g11.stdin" ]] && ! grep -qF -- "${SENT_GW}" "${CAPTURE}/g11.stdin" && ! grep -qF -- "${SENT_CON}" "${CAPTURE}/g11.stdin"'
check C2 "an interpolated .env value (MINDSTONE_EGRESS_UPSTREAM) reaches the checker's stdin" 'grep -qF -- "${SENT_UP}" "${CAPTURE}/g11.stdin"'
check C2 "and never the checker's output or the installer's output" '[[ -f "${CAPTURE}/g11.out" ]] && ! grep -qF -- "${SENT_UP}" "${CAPTURE}/g11.out" && [[ "${out}" != *"${SENT_UP}"* ]]'
check C2 "nor any file in the install folder (but .env) or the installer's TMPDIR" '[[ -z "$(grep -rlF -- "${SENT_UP}" "${PA}" 2>/dev/null | grep -vxF "${PA}/.env" || true)" && -z "$(grep -rlF -- "${SENT_UP}" "${ITMP}" 2>/dev/null || true)" ]]'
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
g5_fails "owned by the manager's uid" "10402 750" "10402 with mode 750"
g5_fails "mode 0755" "65534 755" "65534 with mode 755"
g5_fails "unreadable" unreadable "(unreadable) with mode (unreadable)"
STUB_G5="65534 750" run "${PA}"
check G5 "owned by 65534 with mode 0750: the run goes ahead" '[[ "${rc}" == 0 ]] && called "${RX_G5}" && ! in_order "${RX_G5}" "${RX_STOPCTL}"'

echo "== (G11) the compose files' check fails closed =="
g11_before="$(file_sha "${PA}/.env")"
printf 'services:\n  console:\n    volumes:\n      - /var/run/docker.sock:/var/run/docker.sock\n' >"${PA}/compose.override.yml" 2>/dev/null || true
run "${PA}"
check G11 "an override that binds the Docker socket on another service: refused before up, naming the service and the rule" '[[ "${rc}" != 0 && "${out}" == *"the stack'"'"'s compose files break the engine guard'"'"'s boundary, so the stack wasn'"'"'t started (G11): "* && "${out}" == *"G9, nothing else reaches the engine, the host or the guard'"'"'s and the manager'"'"'s namespaces: console binds /var/run/docker.sock"* ]] && ! called "${RX_UP}"'
check G11 "and .env is put back byte for byte" '[[ "$(file_sha "${PA}/.env")" == "${g11_before}" ]]'
rm -f "${PA}/compose.override.yml"
g11_closed() { # LABEL STUB_G11
  STUB_G11="$2" run "${PA}"
  check G11 "$1: fails closed, before up" '[[ "${rc}" != 0 && "${out}" == *"the engine guard'"'"'s boundary couldn'"'"'t be checked in the MindStone-Agent image just built (G11"* ]] && ! called "${RX_UP}"'
}
g11_closed "a checker that prints nothing and exits 0" empty
g11_closed "a checker that exits 1 without G11_OK" junk
g11_closed "a checker that prints G11_OK but exits 3" ok-rc3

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

echo "== (IN3) (C1) each engine, both ways =="
R_UNTESTED="per-agent sandboxes haven't been tested on this engine yet"
LONG_NAME="$(printf 'a%.0s' {1..64})"
CASE_DH=""; CASE_PROJECT=""; CASE_ENV=""
# both_ways ROW LABEL ENGINE REASON VERDICT [ARGS...]: --agent-sandboxes on SH refuses with REASON, changing nothing; a
# fresh default falls back to the shared sandbox saying REASON, with the verdict VERDICT (refused: the engine's own).
both_ways() {
  local row="$1" label="$2" engine="$3" reason="$4" verdict="$5" before f; shift 5
  [[ -z "${CASE_ENV}" ]] || env_put "${SH}" "${CASE_ENV%%=*}" "${CASE_ENV#*=}"
  before="$(file_sha "${SH}/.env")"
  DOCKER_HOST="${CASE_DH}" RUN_PROJECT="${CASE_PROJECT}" STUB_ENGINE="${engine}" run "${SH}" --agent-sandboxes "$@"
  check "${row}" "${label}: --agent-sandboxes refuses with its own reason, changing nothing" '[[ "${rc}" != 0 && "${out}" == *"${T_REFUSE}${reason}"* && "${out}" == *"Nothing was changed."* && "$(file_sha "${SH}/.env")" == "${before}" ]] && nothing_built && no_project_words'
  [[ -z "${CASE_ENV}" ]] || env_del "${SH}" "${CASE_ENV%%=*}"
  f="${S}/f-${label}"
  if [[ -n "${CASE_ENV}" ]]; then fresh "${f}" "${CASE_ENV}"; else fresh "${f}"; fi
  DOCKER_HOST="${CASE_DH}" RUN_PROJECT="${CASE_PROJECT}" STUB_ENGINE="${engine}" run "${f}" "$@"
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
both_ways IN3 windows windows "Docker is running windows containers (Windows containers?), and per-agent sandboxes need Linux containers" refused
both_ways IN3 unreadable unreadable "Docker's engine couldn't be described (docker info --format failed), so it can't be identified" refused
both_ways IN3 no-endpoint no-endpoint "Docker's endpoint couldn't be read (docker context inspect failed)" refused
for c in v25-old:25.0.4 v24:24.0.9 v23-old:23.0.10 v20:20.10.24; do
  both_ways IN3 "${c%%:*}" "${c%%:*}" "the engine ${c#*:} is older than 26.0, 25.0.5 or 23.0.11 (CVE-2024-29018)" refused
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
guard_gid_pb="$(value "${PB}" MINDSTONE_GUARD_SOCKET_GID)"; socket_gid_pb="$(value "${PB}" MINDSTONE_DOCKER_SOCKET_GID)"
seed "${PB}" "${PB_ID}"
run "${PB}" --no-agent-sandboxes
check IN6 "--no-agent-sandboxes: the manager and the guard are stopped, then this install's containers and networks are removed, before up" '[[ "${rc}" == 0 ]] && in_order "^docker stop mgr$" "^docker rm -f " "^docker network rm " "${RX_UP}" && in_order "^docker stop guard$" "^docker rm -f " && in_order "^docker network disconnect -f netp gw$" "^docker network rm "'
check IN6 "--no-agent-sandboxes: only this install's labeled containers and networks go; another install's stay" 'ours_gone_theirs_kept'
check C6 "--no-agent-sandboxes: .env drops the mode, COMPOSE_FILE and the verdict, keeps the install id and both groups" '! has_key "${PB}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${PB}" COMPOSE_FILE && no_verdict "${PB}" && [[ "$(value "${PB}" MINDSTONE_INSTALL_ID)" == "${PB_ID}" && "$(value "${PB}" MINDSTONE_GUARD_SOCKET_GID)" == "${guard_gid_pb}" && "$(value "${PB}" MINDSTONE_DOCKER_SOCKET_GID)" == "${socket_gid_pb}" ]]'
check C6 "--no-agent-sandboxes: the overlay is gone, no compose call names it, and the summary says they are removed" '[[ ! -e "${PB}/compose.agent-sandboxes.yml" && "${out##*MindStone is running.}" == *"Per-agent sandboxes: removed (--no-agent-sandboxes)"* ]] && ! called "compose.agent-sandboxes.yml"'
seed "${PB}" "${PB_ID}"
run "${PB}"
check IN6 "a shared run with an install id: the sweep runs (the manager and the guard first), before up" '[[ "${rc}" == 0 ]] && in_order "^docker stop mgr$" "^docker rm -f " "^docker network rm " "${RX_UP}"'
check IN6 "a shared run with an install id: only this install's labeled containers and networks go" 'ours_gone_theirs_kept'
check C5 "after --no-agent-sandboxes, the next run writes the engine verdict again" '[[ "${rc}" == 0 ]] && ! has_key "${PB}" MINDSTONE_AGENT_SANDBOXES && verdict_is "${PB}" accepted'

echo "== (C3) (IN5) the printed commands, and a compose.override.yml added later (PC) =="
PC="${S}/pc"
run "${PC}"
out_pc="${out}"
check C3 "the summary says a compose.override.yml added later counts from the installer's next run" '[[ "${rc}" == 0 && "${out##*MindStone is running.}" == *"docker compose in the install folder reads its files from COMPOSE_FILE in .env: a compose.override.yml you add later counts from the installer'"'"'s next run"* ]]'
# resolved CMD: CMD as printed, its docker compose action replaced by config --format json, run through the real docker
# compose with a clean environment; sets cfg and crc.
resolved() {
  local cmd="$1"
  cmd="${cmd%%&& docker compose *}&& docker compose config --format json"
  crc=0; cfg="$(cd / && env -i PATH="${ORIG_PATH}" HOME="${REAL_HOME}" bash -c "${cmd}" 2>&1)" || crc=$?
}
svc_block() { awk -v want="    \"$1\": {" '!s { if ($0 == "  \"services\": {") s = 1; next } !v { if ($0 ~ /^  [}]/) exit; if ($0 == want) v = 1; next } /^    [}]/ { exit } { print }' <<<"${cfg}"; }
per_agent_config() { [[ "${crc}" == 0 ]] && grep -qxF '    "sandbox-guard": {' <<<"${cfg}" && grep -qxF '    "sandbox-manager": {' <<<"${cfg}" && ! grep -qxF '    "sandbox": {' <<<"${cfg}" && svc_block gateway | grep -qF '"MINDSTONE_SANDBOX_MANAGER_URL": "http://sandbox-manager:8091"'; }
MANAGE="$(grep -E '^  (Status|Logs|CLI|Stop|Start): +cd "' <<<"${out_pc}" || true)"
check C3 "the summary prints the Status, Logs, CLI, Stop and Start commands, each cd-ing into the install folder" '[[ "$(grep -c . <<<"${MANAGE}")" == 5 ]] && ! grep -vqF "cd \"${PC}\" && docker compose " <<<"${MANAGE}"'
if [[ -n "${REAL_COMPOSE}" ]]; then
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    label="$(sed -E 's/^  ([A-Za-z]+):.*/\1/' <<<"${line}")"
    resolved "$(sed -E 's/^  [A-Za-z]+: +//' <<<"${line}")"
    check C3 "the printed ${label} command, run as printed with config --format json: sandbox-guard and sandbox-manager, no active sandbox, the gateway's manager URL" 'per_agent_config'
  done <<<"${MANAGE}"
else
  skip C3 "the printed Manage commands, run through docker compose config" "no real docker compose on PATH"
fi
START="$(sed -nE 's/^  Start: +//p' <<<"${out_pc}" | head -n 1)"
printf 'services:\n  gateway:\n    labels:\n      com.example.smoke: override-c3\n' >"${PC}/compose.override.yml" 2>/dev/null || true
if [[ -n "${REAL_COMPOSE}" ]]; then
  resolved "${START}"
  check C3 "a compose.override.yml added after the install isn't read by the printed Start command yet" '[[ "${crc}" == 0 && "${cfg}" != *"override-c3"* ]]'
else
  skip C3 "a compose.override.yml added later, before the next run" "no real docker compose on PATH"
fi
run "${PC}"
check IN5 "with compose.override.yml: compose.yml, the override, then the overlay" '[[ "${rc}" == 0 && "$(files_order)" == "compose.yml compose.override.yml compose.agent-sandboxes.yml " && "$(value "${PC}" COMPOSE_FILE)" == "compose.yml:compose.override.yml:compose.agent-sandboxes.yml" ]]'
if [[ -n "${REAL_COMPOSE}" ]]; then
  resolved "${START}"
  check C3 "after the installer's next run, the printed Start command reads the override too, with the per-agent services" '[[ "${cfg}" == *"override-c3"* ]] && per_agent_config'
else
  skip C3 "the override read after the next run" "no real docker compose on PATH"
fi
run "${PC}" --uninstall
AGAIN="$(sed -nE 's/^Start it again: +//p' <<<"${out}" | head -n 1)"
check C3 "--uninstall prints Start it again, cd-ing into the install folder" '[[ "${rc}" == 0 && "${AGAIN}" == "cd \"${PC}\" && docker compose up -d" ]]'
if [[ -n "${REAL_COMPOSE}" ]]; then
  resolved "${AGAIN}"
  check C3 "after --uninstall, Start it again starts the shared stack: an active sandbox, no sandbox-guard" '[[ "${crc}" == 0 ]] && grep -qxF "    \"sandbox\": {" <<<"${cfg}" && ! grep -qxF "    \"sandbox-guard\": {" <<<"${cfg}"'
else
  skip C3 "Start it again after --uninstall" "no real docker compose on PATH"
fi

echo "== (C4) a fresh install's recorded decision =="
C4A="${S}/c4a"
STUB_APPLY_FAILS=1 run "${C4A}" --users-agents on
check C4 "a fresh per-agent run stopped after the build (the Users' agents step failed): .env is put back with the decision recorded, per-agent" '[[ "${rc}" != 0 && "$(value "${C4A}" MINDSTONE_AGENT_SANDBOXES_FRESH)" == per-agent ]] && ! has_key "${C4A}" MINDSTONE_AGENT_SANDBOXES'
check C4 "and the gateway's volume now holds a config" '[[ -f "${VOLROOT}/ms-c4a_gateway-runtime/data/config.json" ]]'
run "${C4A}"
check C4 "the re-run is per-agent, not shared, though the volume now exists" '[[ "${rc}" == 0 && "$(value "${C4A}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]] && called "/compose.agent-sandboxes.yml "'
check C4 "and the record is removed once the install completes" '! has_key "${C4A}" MINDSTONE_AGENT_SANDBOXES_FRESH'
check C4 "the failed run's message says .env is as it was except the kept per-agent decision" '[[ "${out}" == *"as they were before this run (except MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent, kept in .env so the next run sets up the same)."* ]]'
C4N="${S}/c4n"
STUB_APPLY_FAILS=1 run "${C4N}" --no-agent-sandboxes --users-agents on
check C4 "a fresh run that stops with --no-agent-sandboxes records nothing: only a per-agent decision is kept" '[[ "${rc}" != 0 ]] && ! has_key "${C4N}" MINDSTONE_AGENT_SANDBOXES_FRESH'
C4C="${S}/c4c"
mkdir -p "${C4C}"; (umask 077; printf 'MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent\n' >"${C4C}/.env")
STUB_APPLY_FAILS=1 run "${C4C}" --no-agent-sandboxes --users-agents on
check C4 "a shared run clears an earlier per-agent record, even when it stops and .env is put back, so the next run isn't per-agent again" '[[ "${rc}" != 0 ]] && ! has_key "${C4C}" MINDSTONE_AGENT_SANDBOXES_FRESH'
C4U="${S}/c4u"
mkdir -p "${VOLROOT}/ms-c4u_gateway-runtime/data"; echo '{}' >"${VOLROOT}/ms-c4u_gateway-runtime/data/config.json"
run "${C4U}"
check C4 "an unknown fresh state (a volume and no gateway image to read it with): shared, with the reason printed" '[[ "${rc}" == 0 && "${out}" == *"${T_FALL}whether this is a fresh install couldn'"'"'t be read from the gateway'"'"'s volume (ms-c4u_gateway-runtime"* ]] && ! has_key "${C4U}" MINDSTONE_AGENT_SANDBOXES && ! has_key "${C4U}" MINDSTONE_AGENT_SANDBOXES_FRESH'

echo "== (IN4) the endpoint's other socket path =="
if [[ -n "${ALT_SOCK}" ]]; then
  ALT="${S}/alt"
  STUB_ENGINE=native-alt run "${ALT}"
  check IN4 "an endpoint at ${ALT_SOCK}: .env has that socket and stat's gid for it" '[[ "${rc}" == 0 && "$(value "${ALT}" MINDSTONE_DOCKER_SOCKET)" == "${ALT_SOCK}" && "$(value "${ALT}" MINDSTONE_DOCKER_SOCKET_GID)" == "$(gid_of "${ALT_SOCK}")" ]] && grep -qxF "stat -c %g ${ALT_SOCK}" "${CALLS}"'
else
  skip IN4 "an endpoint at the other socket path" "only ${SOCK} is a socket here"
fi

completed=1
if [[ "${FAILED}" -gt 0 ]]; then echo "Agent sandbox install smoke failed: ${FAILED} check(s) failed, ${PASSED} passed, ${SKIPPED} skipped."; exit 1; fi
echo "Agent sandbox install smoke passed: ${PASSED} checks, ${SKIPPED} skipped."
