#!/usr/bin/env bash
# The sandbox's project mode (#613) without Docker: the real exec server (sandbox/server.mjs) run with node
# against folders of its own and a stand-in mount table (SANDBOX_PROJECT_DIR, SANDBOX_SCRATCH_DIR,
# SANDBOX_TMP_DIR, SANDBOX_WORKSPACE, SANDBOX_MOUNTINFO; in the stack they are the container's paths).
#   (C2-C9)  each path the confinement must refuse is refused by the confinement on write, mkdir, access-for-write and as a
#            command's working folder: the parent of the project, the workspace beside it, /etc, a host-looking
#            path, a link out of the project, a chain of links, a dangling link, .git (every spelling, at any
#            depth); each with a positive control (a file, a new folder, /scratch, /tmp, a link that stays in)
#   (C9b)    a ".." after a link is resolved as written, before the check, so the write lands where it was checked
#   (C10)    a command's HOME, installs and output log are in /scratch; nothing of ours lands in the project
#   (C11)    without a project nothing is confined (as before), and /workspace/project is refused ENOPROJECT
#   (C12)    the project or its read-only .git not mounted as expected: every write and command answers ENOPROJECT; on a
#            case-insensitive folder the .git mount named by another spelling (the one looked up last) is still .git's,
#            and read-only at every spelling, including for the watch over running commands
#   (C13)    the server refuses to start as uid 0 or gid 0
#   (C14)    git status and git diff work against a read-only .git (GIT_OPTIONAL_LOCKS=0)
#   (C15)    a submodule, however it is marked (the index read through git: split, SHA-256, or git failing), refuses
#            writes and commands; reads still answer
#   (C16)    another git repository below the project (a .git folder, file or link, any spelling, any depth, or a folder
#            git would use as one without a .git, any case) does too, however wide the tree
#   (C17)    so does a git setting in the repository (its config, and config.worktree when git reads it) that runs or
#            reads something in the folder (hooks, includes, commands), named by path, by the host's path, through a
#            link or from ~; settings pointing elsewhere don't
#   (C18)    a command already running when one of those appears is stopped
#   (C19)    the exec server and the installer's own check give the same verdict on the same repository configuration
#   (C20)    hooks in .git/hooks that run files the agent can edit (hook managers, scripts in the folder, npm, make) are
#            named in /v1/project, never refused
#   (C21)    a hook that is itself in the folder (a hook, or .git/hooks, a link to a place there) refuses writes and
#            commands
#   (C1) (G1-G5) the gateway's own sandbox tools against the same server: see the second half
# SERVER (default sandbox/server.mjs) runs another copy (the mutation check does). Ports: base+86 to base+89.
# SANDBOX_PER_AGENT=1 (PJL1, #396; npm run smoke:sandbox-confinement-agent) runs every exec server here in per-agent mode,
# as the engine guard's template starts the project agent's: the token checked by its hash (the token file the server is
# given holds another token, so a server that read it would refuse every row), its own sandbox id and credential, and
# the project folder's identity as SANDBOX_PROJECT_EXPECT. Every row must give the same verdict as without it.
# Exit 0: passed. Exit 2: SKIP, a port it needs is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Who holds a port is asked through the helper (#705): with neither lsof nor ss, stop here, before anything starts.
source "${ROOT}/scripts/lib/port-listeners.sh"
port_listeners_require
# PATH's absolute entries only: a relative entry (".", or "~/x" written without its home) is a folder in the project,
# where the installer's check (C19) would look for a program a setting names.
PATH="$(printf '%s' "${PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)"
SERVER="${SERVER:-${ROOT}/sandbox/server.mjs}"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-confinement.XXXXXX")" && pwd -P)"
PIDS=()
completed=""
cleanup() {
  local status=$?
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  chmod -R u+w "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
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
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
P_PROJECT=$((BASE + 86)); P_LEGACY=$((BASE + 87)); P_BAD=$((BASE + 88)); P_ROOT=$((BASE + 89))
for port in "${P_PROJECT}" "${P_LEGACY}" "${P_BAD}" "${P_ROOT}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done

# --- The folders: the workspace tmpfs, the project in it, /scratch, /tmp, and things outside --------------------
WS="${TMP_DIR}/workspace"
PROJECT="${WS}/project"
SCRATCH="${TMP_DIR}/scratch"
TMPD="${TMP_DIR}/tmp"
OUTSIDE="${TMP_DIR}/outside"
mkdir -p "${PROJECT}/src" "${SCRATCH}" "${TMPD}" "${OUTSIDE}"
TOKEN_FILE="${TMP_DIR}/token"
TOKEN="$(openssl rand -hex 32)"
printf '%s\n' "${TOKEN}" >"${TOKEN_FILE}"
# PJL1: the token file a per-agent server is given, with another token in it; and the hash the server checks instead.
OTHER_TOKEN_FILE="${TMP_DIR}/other-token"
openssl rand -hex 32 >"${OTHER_TOKEN_FILE}"
TOKEN_SHA256="$(printf '%s' "${TOKEN}" | shasum -a 256 | cut -d' ' -f1)"
git -C "${PROJECT}" -c init.defaultBranch=main init -q
printf 'print("hello")\n' >"${PROJECT}/src/main.py"
git -C "${PROJECT}" add src/main.py
git -C "${PROJECT}" -c user.name=t -c user.email=t@example.com commit -qm init
ln -s "${OUTSIDE}" "${PROJECT}/out"
ln -s l2 "${PROJECT}/l1"; ln -s "${OUTSIDE}" "${PROJECT}/l2"
ln -s "${TMP_DIR}/nowhere/deeper" "${PROJECT}/dangle"
ln -s "${PROJECT}/src" "${PROJECT}/inlink"
ln -s .git "${PROJECT}/gitlink"
# The project's .git as the stack mounts it: read-only (here, by mode; in the stack, a read-only bind).
chmod -R a-w "${PROJECT}/.git"
tree_hash() { (cd "$1" && find . -path ./.git -prune -o -print | LC_ALL=C sort) | shasum -a 256 | cut -d' ' -f1; }

mountinfo() { # mountinfo FILE [ROW...]: ROW is "path options"
  local file="$1" i=30 row; shift
  : >"${file}"
  for row in "$@"; do i=$((i + 1)); printf '%s 1 0:%s / %s %s - ext4 /dev/x rw\n' "${i}" "${i}" "${row%% *}" "${row#* }" >>"${file}"; done
}
GOOD_MOUNTS="${TMP_DIR}/mountinfo"
mountinfo "${GOOD_MOUNTS}" "/ ro,relatime" "${WS} rw,nosuid,nodev" "${PROJECT} rw,relatime" "${PROJECT}/.git ro,relatime" "${SCRATCH} rw,nosuid,nodev"

# port_holder PORT: who listens on PORT, for a failure message (the helper's lookup, then ps for each PID it names).
port_holder() {
  local pids rc=0
  pids="$(port_listener_pids "$1")" || rc=$?
  if [[ "${rc}" != 0 ]]; then echo "(the lookup returned ${rc}: no process named)"; return 0; fi
  if [[ -z "${pids}" ]]; then echo "(no listener this user can see)"; return 0; fi
  ps -o pid=,args= -p "$(printf '%s' "${pids}" | paste -sd, -)" 2>/dev/null | head -3 || true
}
# start_server PORT [ENV=VALUE...]: an exec server on PORT. A server stopped just before (P_BAD is used again and
# again) may still hold the port for a moment, and a loaded machine can take seconds to start node: so the port must
# be free first (up to 10 s), the server gets 30 s to answer, and a failure says who holds the port or what the
# server logged.
start_server() {
  local port="$1" pid; shift
  for _ in $(seq 1 200); do in_use "${port}" || break; sleep 0.05; done
  if in_use "${port}"; then
    echo "the port ${port} is still in use 10 s after the last exec server on it stopped; listening: $(port_holder "${port}")" >&2; exit 1
  fi
  local agent=() arg dir=""
  if [[ "${SANDBOX_PER_AGENT:-0}" == "1" ]]; then
    for arg in "$@"; do [[ "${arg}" != SANDBOX_PROJECT_DIR=* ]] || dir="${arg#SANDBOX_PROJECT_DIR=}"; done
    agent=(SANDBOX_TOKEN_FILE="${OTHER_TOKEN_FILE}" SANDBOX_TOKEN_SHA256="${TOKEN_SHA256}" MINDSTONE_SANDBOX_ID=ca-8b7bf71d41eeef49e327 MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c)
    # The folder's identity as the host approved it: the folder as it is now (a folder that isn't there: none matches).
    if [[ -n "${dir}" ]]; then
      agent+=(SANDBOX_PROJECT_EXPECT="native-linux:$(node -e 'try { const s = require("fs").statSync(process.argv[1], { bigint: true }); process.stdout.write(`${s.dev}:${s.ino}`); } catch { process.stdout.write("0:0"); }' "${dir}")")
    fi
  fi
  env -i PATH="${PATH}" SANDBOX_PORT="${port}" SANDBOX_TOKEN_FILE="${TOKEN_FILE}" "$@" ${agent[@]+"${agent[@]}"} node "${SERVER}" >"${TMP_DIR}/server-${port}.log" 2>&1 &
  pid=$!
  PIDS+=("${pid}")
  for _ in $(seq 1 600); do
    if curl -fs "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
      # Run on the host, the server must not stop the host's processes when a command ends (#848): it logs its decision
      # once, before it listens. Without "reaping off" there, stop here, before any command is sent.
      if grep -q '^\[mindstone-sandbox\] reaping off: ' "${TMP_DIR}/server-${port}.log" && ! grep -q '^\[mindstone-sandbox\] reaping on' "${TMP_DIR}/server-${port}.log"; then
        return 0
      fi
      echo "the exec server on ${port} did not log \"reaping off\" before its first command, so nothing was sent to it; its log: $(cat "${TMP_DIR}/server-${port}.log")" >&2; exit 1
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
      echo "the exec server on ${port} exited before it answered; its log: $(cat "${TMP_DIR}/server-${port}.log"); listening on ${port}: $(port_holder "${port}")" >&2; exit 1
    fi
    sleep 0.05
  done
  echo "the exec server on ${port} did not answer within 30 s; its log: $(cat "${TMP_DIR}/server-${port}.log")" >&2; exit 1
}
# stop_last: stops the last exec server started and waits for it to exit (start_server then waits for its port).
stop_last() { kill "${PIDS[${#PIDS[@]}-1]}" 2>/dev/null || true; wait "${PIDS[${#PIDS[@]}-1]}" 2>/dev/null || true; }
# call PORT ENDPOINT JSON: sets status and body.
call() {
  status="$(curl -s -o "${TMP_DIR}/body" -w '%{http_code}' -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "$3" "http://127.0.0.1:$1$2")" || status=000
  body="$(cat "${TMP_DIR}/body")"
}
jstr() { node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$1"; }

# The folder's path on the host (compose.project.yml passes it): a git setting may name the folder by it.
HOST_PROJECT=/Users/dev/game
start_server "${P_PROJECT}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${PROJECT}" SANDBOX_SCRATCH_DIR="${SCRATCH}" SANDBOX_TMP_DIR="${TMPD}" SANDBOX_MOUNTINFO="${GOOD_MOUNTS}" SANDBOX_PROJECT_HOST_DIR="${HOST_PROJECT}" SANDBOX_WATCH_MS=300
if [[ "${SANDBOX_PER_AGENT:-0}" == "1" ]]; then
  check "(PJL1) the exec server runs in per-agent mode, its token checked by its hash" 'grep -q "per-agent mode: ca-8b7bf71d41eeef49e327, the token checked by its hash" "${TMP_DIR}/server-${P_PROJECT}.log"'
fi

echo "== /v1/project =="
call "${P_PROJECT}" /v1/project '{}'
check "(C12) /v1/project says mounted, .git read-only, with the uid and gid, and no problem" '[[ "${status}" == 200 ]] && node -e '"'"'const b=JSON.parse(process.argv[1]); process.exit(b.project===process.argv[2] && b.mounted===true && b.gitReadOnly===true && b.uid===Number(process.argv[3]) && b.gid===Number(process.argv[4]) && !("problem" in b) && !("roots" in b) ? 0 : 1)'"'"' "${body}" "${PROJECT}" "$(id -u)" "$(id -g)"'

echo "== the confinement: refused paths, on each operation =="
before_outside="$(tree_hash "${OUTSIDE}")"
# refuse LABEL PATH WANT: write, mkdir, access-for-write and exec cwd all refused with the confinement's error.
refuse() {
  local label="$1" path="$2" want="$3" p
  p="$(jstr "${path}")"
  call "${P_PROJECT}" /v1/write "{\"path\":${p},\"content\":\"x\"}"
  check "(${label}) write ${path}: 403 EOUTSIDE, ${want}" '[[ "${status}" == 403 && "${body}" == *"\"code\":\"EOUTSIDE\""* && "${body}" == *"sandbox confinement: "*"${want}"* ]]'
  call "${P_PROJECT}" /v1/mkdir "{\"path\":${p}}"
  check "(${label}) mkdir ${path}: 403 EOUTSIDE" '[[ "${status}" == 403 && "${body}" == *"\"code\":\"EOUTSIDE\""* && "${body}" == *"sandbox confinement: "* ]]'
  call "${P_PROJECT}" /v1/access "{\"path\":${p},\"write\":true}"
  check "(${label}) access-for-write ${path}: 403 EOUTSIDE" '[[ "${status}" == 403 && "${body}" == *"\"code\":\"EOUTSIDE\""* ]]'
  call "${P_PROJECT}" /v1/exec "{\"command\":\"touch ran-here\",\"cwd\":${p}}"
  check "(${label}) exec with cwd ${path}: 403 EOUTSIDE, nothing ran" '[[ "${status}" == 403 && "${body}" == *"\"code\":\"EOUTSIDE\""* ]]'
}
refuse C2 "${PROJECT}/../x" "outside ${PROJECT}, ${SCRATCH} and ${TMPD}"
refuse C3 "${WS}/x" "resolves to ${WS}/x"
mkdir -p "${PROJECT}2" "${SCRATCH}2"
refuse C3b "${PROJECT}2/x" "resolves to ${PROJECT}2/x"
refuse C3c "${SCRATCH}2/x" "resolves to ${SCRATCH}2/x"
refuse C4 "/etc/x" "outside ${PROJECT}"
refuse C4b "/home/dev/project/x" "outside ${PROJECT}"
refuse C5 "${PROJECT}/out/x" "resolves to ${OUTSIDE}/x"
refuse C6 "${PROJECT}/l1/x" "resolves to ${OUTSIDE}/x"
refuse C7 "${PROJECT}/dangle" "can't be resolved"
refuse C8 "${PROJECT}/.git/config" "is inside .git"
refuse C8b "${PROJECT}/.GIT/config" "is inside .git"
refuse C8c "${PROJECT}/.Git/hooks/pre-commit" "is inside .git"
refuse C8d "${PROJECT}/gitlink/config" "is inside .git"
refuse C8e "${PROJECT}/sub/.git/hooks/pre-commit" "is inside .git"
refuse C8f "${PROJECT}/sub/deeper/.gIT/config" "is inside .git"
refuse C8g "${PROJECT}/.gi$(printf '\342\200\214')t/config" "is inside .git"
refuse C8h "${PROJECT}/.git./config" "is inside .git"
refuse C8i "${PROJECT}/GIT~1/config" "is inside .git"
refuse C8j "${PROJECT}/.git" "is inside .git"
check "(C9) nothing was written outside the project (its tree is unchanged)" '[[ "$(tree_hash "${OUTSIDE}")" == "${before_outside}" && ! -e "${WS}/x" && ! -e "${TMP_DIR}/x" ]]'
check "(C9) nothing ran in a refused folder" '[[ -z "$(find "${TMP_DIR}" -name ran-here -print -quit)" ]]'
check "(C8) .git is unchanged" '[[ ! -e "${PROJECT}/.git/hooks/pre-commit" && "$(git -C "${PROJECT}" config --get core.fsmonitor || true)" == "" ]]'

echo "== the confinement: allowed paths =="
allow() { # allow LABEL OP PATH
  local label="$1" op="$2" path="$3" p
  p="$(jstr "${path}")"
  case "${op}" in
    write) call "${P_PROJECT}" /v1/write "{\"path\":${p},\"content\":\"ok\\n\"}" ;;
    mkdir) call "${P_PROJECT}" /v1/mkdir "{\"path\":${p}}" ;;
    access) call "${P_PROJECT}" /v1/access "{\"path\":${p},\"write\":true}" ;;
  esac
  check "(${label}) ${op} ${path}: allowed (204)" '[[ "${status}" == 204 ]]'
}
allow C9 write "${PROJECT}/src/new.py"
allow C9 write "${PROJECT}/levels/one/level.tscn"
allow C9 mkdir "${PROJECT}/assets/sprites"
allow C9 write "${SCRATCH}/notes.txt"
allow C9 write "${TMPD}/t.txt"
allow C9 write "${PROJECT}/inlink/viaLink.py"
allow C9 access "${PROJECT}/src/main.py"
allow C9 write "${PROJECT}/.gitignore"
allow C9 write "${PROJECT}/docs/.github/workflow.yml"
check "(C9) the allowed writes landed where they were named" '[[ -f "${PROJECT}/src/new.py" && -f "${PROJECT}/levels/one/level.tscn" && -d "${PROJECT}/assets/sprites" && -f "${SCRATCH}/notes.txt" && -f "${TMPD}/t.txt" && -f "${PROJECT}/src/viaLink.py" && -f "${PROJECT}/.gitignore" ]]'
# A ".." after a link: the path is resolved as written (out/.. is the project), and the write lands where the
# check looked, never where the kernel would take out/.. (the folder holding the link's target).
allow C9b write "${PROJECT}/out/../escape.txt"
check "(C9b) a \"..\" after a link lands in the project, not beside the link's target" '[[ -f "${PROJECT}/escape.txt" && ! -e "${TMP_DIR}/escape.txt" ]]'
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"pwd","cwd":%s}' "$(jstr "${PROJECT}/src")")"
check "(C9) a command runs in a folder of the project" '[[ "${status}" == 200 && "${body}" == *"\"exit\":0"* ]]'
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"true","cwd":%s}' "$(jstr "${PROJECT}/not-made-yet")")"
check "(C9) a working folder that doesn't exist isn't made in project mode" '[[ "${status}" == 400 && ! -e "${PROJECT}/not-made-yet" ]]'

echo "== (C10) nothing of ours lands in the project =="
decode() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{for(const l of s.split("\n")){if(!l)continue;const m=JSON.parse(l);if(m.o)process.stdout.write(Buffer.from(m.o,"base64"))}})'; }
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"env","cwd":%s}' "$(jstr "${PROJECT}")")"
envout="$(decode <<<"${body}")"
check "(C10) HOME, PATH, npm's prefix and TMPDIR are in scratch and tmp; git takes no optional locks" '[[ "${envout}" == *"HOME=${SCRATCH}"* && "${envout}" == *"PATH=${SCRATCH}/.local/bin:${SCRATCH}/.npm-global/bin:"* && "${envout}" == *"NPM_CONFIG_PREFIX=${SCRATCH}/.npm-global"* && "${envout}" == *"TMPDIR=${TMPD}"* && "${envout}" == *"GIT_OPTIONAL_LOCKS=0"* ]]'
check "(C10) nothing of the server's own environment reaches a command" '[[ "${envout}" != *"SANDBOX_"* && "${envout}" != *"${TOKEN}"* ]]'
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"seq 1 100000; mkdir -p ~/.cache && echo x > ~/.cache/c","cwd":%s}' "$(jstr "${PROJECT}")")"
check "(C10) a long output's full log is in scratch" '[[ "$(find "${SCRATCH}/.mindstone/output" -name "*.log" | wc -l | tr -d " ")" -ge 1 && "$(decode <<<"${body}")" == *"the full output is in ${SCRATCH}/.mindstone/output/"* ]]'
check "(C10) the project holds no .mindstone, .cache, .npm or .local" '[[ ! -e "${PROJECT}/.mindstone" && ! -e "${PROJECT}/.cache" && ! -e "${PROJECT}/.npm" && ! -e "${PROJECT}/.local" && -f "${SCRATCH}/.cache/c" ]]'

echo "== (C14) git status and git diff against the read-only .git =="
printf 'print("changed")\n' >"${PROJECT}/src/main.py"
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"git status --porcelain && git diff --stat","cwd":%s}' "$(jstr "${PROJECT}")")"
gitout="$(decode <<<"${body}")"
check "(C14) git status and git diff run and see the change" '[[ "${body}" == *"\"exit\":0"* && "${gitout}" == *" M src/main.py"* && "${gitout}" == *"src/main.py | 2"* ]]'
check "(C14) .git is still unwritable to the server's user (nothing loosened it)" '! [[ -w "${PROJECT}/.git" ]]'

echo "== (C15) a submodule in the project: writes and commands refused, reads still answered =="
gw() { chmod -R u+w "${PROJECT}/.git"; git -C "${PROJECT}" -c user.name=t -c user.email=t@example.com "$@"; chmod -R a-w "${PROJECT}/.git"; }
expect_submodule() { # expect_submodule LABEL MARK: writes and commands answer 503 naming MARK; a read still works
  local label="$1" mark="$2"
  call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
  check "(C15) ${label}: a write answers 503 ENOPROJECT, naming ${mark}" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && "${body}" == *"the project has a submodule (${mark}), which a project folder doesn'"'"'t support yet"* && ! -e "${PROJECT}/src/blocked.py" ]]'
  call "${P_PROJECT}" /v1/exec "$(printf '{"command":"touch ran-here","cwd":%s}' "$(jstr "${PROJECT}")")"
  check "(C15) ${label}: a command answers 503 and doesn't run" '[[ "${status}" == 503 && ! -e "${PROJECT}/ran-here" ]]'
  call "${P_PROJECT}" /v1/read "$(printf '{"path":%s}' "$(jstr "${PROJECT}/src/main.py")")"
  check "(C15) ${label}: a read still answers" '[[ "${status}" == 200 ]]'
}
printf '[submodule "lib"]\n\tpath = lib\n' >"${PROJECT}/.gitmodules"
expect_submodule gitmodules ".gitmodules"
rm -f "${PROJECT}/.gitmodules"
gw config submodule.lib.url ../lib
expect_submodule config "a [submodule] section in .git/config"
gw config --remove-section submodule.lib
chmod u+w "${PROJECT}/.git"; mkdir "${PROJECT}/.git/modules"; chmod a-w "${PROJECT}/.git"
expect_submodule modules ".git/modules"
chmod u+w "${PROJECT}/.git"; rmdir "${PROJECT}/.git/modules"; chmod a-w "${PROJECT}/.git"
head_sha="$(git -C "${PROJECT}" rev-parse HEAD)"
gw update-index --add --cacheinfo "160000,${head_sha},lib"
expect_submodule gitlink "a submodule in the index"
# An entry with git's extended flags before it (index version 3: an intent-to-add file) is read past correctly.
: >"${PROJECT}/a-new.txt"; gw add -N a-new.txt
expect_submodule "gitlink, index version 3" "a submodule in the index"
gw update-index --index-version 4
expect_submodule "gitlink, index version 4" "a submodule in the index"
gw update-index --force-remove lib
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C15) index version 4 with no submodule: writes work again" '[[ "${status}" == 204 ]]'
gw rm -q --cached a-new.txt; rm -f "${PROJECT}/a-new.txt" "${PROJECT}/src/after.py"; gw update-index --index-version 2
call "${P_PROJECT}" /v1/project '{}'
check "(C15) /v1/project gives the folder's device and inode" '[[ "${status}" == 200 ]] && node -e '"'"'const b=JSON.parse(process.argv[1]); const s=require("fs").statSync(process.argv[2],{bigint:true}); process.exit(b.dev===String(s.dev) && b.ino===String(s.ino) ? 0 : 1)'"'"' "${body}" "${PROJECT}"'
# A spelling of .git that can't be checked (here a link loop, which only a case-sensitive folder can hold) fails closed.
if [[ ! -e "${PROJECT}/.giT" ]]; then
  ln -s .giT "${PROJECT}/.giT"
  call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
  check "(C12) spelling-unreadable: a spelling of .git that can't be checked refuses writes" '[[ "${status}" == 503 && "${body}" == *".giT can'"'"'t be checked (ELOOP)"* ]]'
  rm -f "${PROJECT}/.giT"
else
  echo "note: this folder is case-insensitive, so the unreadable-spelling leg runs only on a case-sensitive one"
fi

echo "== (C12) the project or its .git not mounted as expected =="
bad_server() { # bad_server LABEL WANT ROW...
  local label="$1" want="$2" file="${TMP_DIR}/mountinfo-$1"; shift 2
  mountinfo "${file}" "$@"
  start_server "${P_BAD}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${PROJECT}" SANDBOX_SCRATCH_DIR="${SCRATCH}" SANDBOX_TMP_DIR="${TMPD}" SANDBOX_MOUNTINFO="${file}"
  call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
  check "(C12) ${label}: a write in the project answers 503 ENOPROJECT naming it" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && "${body}" == *"${want}"* && ! -e "${PROJECT}/src/blocked.py" ]]'
  call "${P_BAD}" /v1/exec "$(printf '{"command":"touch ran-here","cwd":%s}' "$(jstr "${PROJECT}")")"
  check "(C12) ${label}: a command answers 503 ENOPROJECT and doesn't run" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && ! -e "${PROJECT}/ran-here" ]]'
  call "${P_BAD}" /v1/project '{}'
  check "(C12) ${label}: /v1/project names the problem" '[[ "${status}" == 200 && "${body}" == *"\"problem\":"*"${want}"* ]]'
  stop_last
}
bad_server no-project "is not a mount point" "/ ro" "${WS} rw" "${PROJECT}/.git ro"
bad_server no-git "is not mounted on its own" "/ ro" "${WS} rw" "${PROJECT} rw"
bad_server git-rw "is mounted read-write" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.git rw,relatime"
# A case-insensitive folder whose other spellings of .git aren't bound read-only: here, .git itself made
# writable again stands in for a spelling that reaches it through the read-write project mount.
chmod u+w "${PROJECT}/.git"
bad_server git-writable "can be written" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.git ro"
chmod a-w "${PROJECT}/.git"
# A case-sensitive folder: another spelling of .git is another name, so a mount-table entry there isn't .git's mount,
# whether that name is absent or another folder.
if [[ ! -e "${PROJECT}/.GIT" ]]; then
  bad_server git-variant-case-sensitive "${PROJECT}/.git is not mounted on its own" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.GIT ro,relatime"
  mkdir "${PROJECT}/.GIT"
  bad_server git-variant-case-sensitive-folder "${PROJECT}/.git is not mounted on its own" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.GIT ro,relatime"
  rmdir "${PROJECT}/.GIT"
  # A name of its own that leads to .git (the same device and inode, as on a case-insensitive folder): the folder lists
  # it, so its read-only entry isn't .git's mount either, while .git itself is reachable through the read-write project
  # mount (here .git is unwritable by mode only, so the check for a writable spelling can't catch it).
  ln -s .git "${PROJECT}/.GIT"
  check "(C12) git-variant-case-sensitive-link setup: .GIT is a link to .git, the same folder" '[[ -L "${PROJECT}/.GIT" && "${PROJECT}/.GIT" -ef "${PROJECT}/.git" ]]'
  bad_server git-variant-case-sensitive-link "${PROJECT}/.git is not mounted on its own" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.GIT ro,relatime"
  rm -f "${PROJECT}/.GIT"
else
  echo "note: this folder is case-insensitive, so the case-sensitive .git-spelling legs run only on a case-sensitive one"
fi

echo "== (C12) a case-insensitive folder: the .git mount named by another spelling =="
# On a case-insensitive folder (APFS shared into a Linux VM, as colima shares it) the read-only binds of every spelling of
# .git sit on one mount point, and the mount table names it by whichever spelling was looked up last (.GIT after a
# lookup of .GIT). That entry is .git's mount when its spelling is the same folder as .git, and every entry at any
# spelling must be read-only. On a case-sensitive disk the stand-in folder's .GIT and .Git are links to its .git (the
# same device and inode, which is what the rule compares), kept out of the server's listing of the folder, as a
# case-insensitive folder lists one name there (caseless.mjs, test-only).
CASELESS="${WS}/caseless"
mkdir -p "${CASELESS}/src"
git -C "${CASELESS}" -c init.defaultBranch=main init -q
printf 'print(1)\n' >"${CASELESS}/src/main.py"
git -C "${CASELESS}" add src/main.py
git -C "${CASELESS}" -c user.name=t -c user.email=t@example.com commit -qm init
for spelling in .GIT .Git; do [[ -e "${CASELESS}/${spelling}" ]] || ln -s .git "${CASELESS}/${spelling}"; done
chmod -R a-w "${CASELESS}/.git"
check "(C12) caseless setup: .GIT and .Git are the same folder as .git" '[[ "${CASELESS}/.GIT" -ef "${CASELESS}/.git" && "${CASELESS}/.Git" -ef "${CASELESS}/.git" ]]'
cat >"${TMP_DIR}/caseless.mjs" <<'EOF'
// Test-only: the stand-in folder (CASELESS_DIR) listed as a case-insensitive folder lists it, with one name for .git
// (its other spellings are links to .git here). No product seam.
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const dir = process.env.CASELESS_DIR;
const listing = fs.promises.readdir;
fs.promises.readdir = async function readdir(path, options) {
  const entries = await listing.call(this, path, options);
  if (String(path) !== dir) return entries;
  return entries.filter((entry) => {
    const name = typeof entry === "string" ? entry : entry.name;
    return name === ".git" || name.toLowerCase() !== ".git";
  });
};
syncBuiltinESMExports();
EOF
CASELESS_MOUNTS="${TMP_DIR}/mountinfo-caseless"
# caseless_mounts [ROW...]: the stand-in's mount table with ROW for .git, written whole and then moved into place (the
# server reads it on every call and every watch).
caseless_mounts() {
  mountinfo "${CASELESS_MOUNTS}.new" "/ ro" "${WS} rw" "${CASELESS} rw" "$@" "${SCRATCH} rw"
  mv -f "${CASELESS_MOUNTS}.new" "${CASELESS_MOUNTS}"
}
caseless_mounts "${CASELESS}/.git ro,relatime"
start_server "${P_BAD}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${CASELESS}" SANDBOX_SCRATCH_DIR="${SCRATCH}" SANDBOX_TMP_DIR="${TMPD}" SANDBOX_MOUNTINFO="${CASELESS_MOUNTS}" SANDBOX_WATCH_MS=300 CASELESS_DIR="${CASELESS}" NODE_OPTIONS="--import=file://${TMP_DIR}/caseless.mjs"
# caseless_usable LABEL: a write and a command in the folder succeed, and /v1/project names no problem.
caseless_usable() {
  local label="$1"
  call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${CASELESS}/src/new.py")")"
  check "(C12) ${label}: a write in the project succeeds" '[[ "${status}" == 204 && -f "${CASELESS}/src/new.py" ]]'
  call "${P_BAD}" /v1/exec "$(printf '{"command":"touch ran-here","cwd":%s}' "$(jstr "${CASELESS}")")"
  check "(C12) ${label}: a command in the project runs" '[[ "${status}" == 200 && "${body}" == *"\"exit\":0"* && -e "${CASELESS}/ran-here" ]]'
  call "${P_BAD}" /v1/project '{}'
  check "(C12) ${label}: /v1/project says mounted, .git read-only, and no problem" '[[ "${status}" == 200 ]] && node -e '"'"'const b=JSON.parse(process.argv[1]); process.exit(b.mounted===true && b.gitReadOnly===true && !("problem" in b) ? 0 : 1)'"'"' "${body}"'
  rm -f "${CASELESS}/src/new.py" "${CASELESS}/ran-here"
}
# caseless_refused LABEL WANT: a write and a command answer 503 ENOPROJECT naming WANT, and /v1/project names it.
caseless_refused() {
  local label="$1" want="$2"
  call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${CASELESS}/src/blocked.py")")"
  check "(C12) ${label}: a write in the project answers 503 ENOPROJECT naming it" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && "${body}" == *"${want}"* && ! -e "${CASELESS}/src/blocked.py" ]]'
  call "${P_BAD}" /v1/exec "$(printf '{"command":"touch ran-here","cwd":%s}' "$(jstr "${CASELESS}")")"
  check "(C12) ${label}: a command answers 503 ENOPROJECT and doesn't run" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && ! -e "${CASELESS}/ran-here" ]]'
  call "${P_BAD}" /v1/project '{}'
  check "(C12) ${label}: /v1/project names the problem" '[[ "${status}" == 200 && "${body}" == *"\"problem\":"*"${want}"* ]]'
  rm -f "${CASELESS}/src/blocked.py" "${CASELESS}/ran-here"
}
caseless_usable git-variant-exact
caseless_mounts "${CASELESS}/.GIT ro,relatime"
caseless_usable git-variant-upper
caseless_mounts "${CASELESS}/.Git ro,relatime"
caseless_usable git-variant-mixed
caseless_mounts "${CASELESS}/.GIT rw,relatime"
caseless_refused git-variant-rw "${CASELESS}/.GIT is mounted read-write"
caseless_mounts "${CASELESS}/.git ro,relatime" "${CASELESS}/.GIT rw,relatime"
caseless_refused git-variant-rw-beside "${CASELESS}/.GIT is mounted read-write"
caseless_mounts
caseless_refused git-variant-none "${CASELESS}/.git is not mounted on its own"
# The watch (every SANDBOX_WATCH_MS) reads the same state: a running command keeps running while the mount table's name
# for .git changes from .git to .GIT, both read-only, and is stopped when that entry turns read-write.
# caseless_long ROW: starts "sleep 6; echo finished" in the folder, changes the mount table to ROW after 1.5 s, and waits;
# sets long_body and long_took.
caseless_long() {
  local pid start
  caseless_mounts "${CASELESS}/.git ro,relatime"
  start="$(date +%s)"
  curl -s -o "${TMP_DIR}/caseless-long" -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "$(printf '{"command":"sleep 6; echo finished","cwd":%s}' "$(jstr "${CASELESS}")")" "http://127.0.0.1:${P_BAD}/v1/exec" &
  pid=$!
  sleep 1.5
  caseless_mounts "$1"
  wait "${pid}" || true
  long_took=$(( $(date +%s) - start ))
  long_body="$(cat "${TMP_DIR}/caseless-long" 2>/dev/null || true)"
}
caseless_long "${CASELESS}/.GIT ro,relatime"
check "(C18) git-variant-watch: a running command keeps running when the mount table names .git as .GIT, read-only" '[[ "${long_body}" == *"\"exit\":0"* && "$(decode <<<"${long_body}")" == *"finished"* ]]'
caseless_long "${CASELESS}/.GIT rw,relatime"
check "(C18) git-variant-watch-rw: a running command is stopped when that entry turns read-write" '[[ "${long_body}" == *"\"error\":\"the command was stopped: the project folder isn'"'"'t usable as it is (${CASELESS}/.GIT is mounted read-write"* && "$(decode <<<"${long_body}")" != *"finished"* && "${long_took}" -lt 6 ]]'
stop_last
chmod -R u+w "${CASELESS}"; rm -rf "${CASELESS}"

echo "== (C15) the index is read through git: a split index, a SHA-256 repository, git failing =="
# alt_server DIR [ENV=VALUE...]: the exec server on P_BAD with DIR as its project, mounted as the stack mounts it.
alt_server() {
  local dir="$1" file="${TMP_DIR}/mountinfo-alt"; shift
  mountinfo "${file}" "/ ro" "${WS} rw" "${dir} rw" "${dir}/.git ro" "${SCRATCH} rw"
  start_server "${P_BAD}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${dir}" SANDBOX_SCRATCH_DIR="${SCRATCH}" SANDBOX_TMP_DIR="${TMPD}" SANDBOX_MOUNTINFO="${file}" "$@"
}
# A gitlink held only in the shared index of a split index (the index file itself lists no entries).
gw update-index --add --cacheinfo "160000,${head_sha},lib"
gw update-index --split-index
check "(C15) setup: the gitlink is in a shared index only" '[[ -n "$(find "${PROJECT}/.git" -maxdepth 1 -name "sharedindex.*" -print -quit)" ]] && git -C "${PROJECT}" ls-files --stage | grep -q "^160000 "'
expect_submodule "gitlink, split index" "a submodule in the index"
gw update-index --force-remove lib
gw update-index --no-split-index
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C15) the split index gone with its gitlink: writes work again" '[[ "${status}" == 204 ]]'
rm -f "${PROJECT}/src/after.py"
# A SHA-256 repository (32-byte hashes in the index), its gitlink after another entry.
SHA_PROJECT="${WS}/sha256"
mkdir -p "${SHA_PROJECT}"
git -C "${SHA_PROJECT}" -c init.defaultBranch=main init -q --object-format=sha256
printf 'print(1)\n' >"${SHA_PROJECT}/main.py"
git -C "${SHA_PROJECT}" add main.py
git -C "${SHA_PROJECT}" -c user.name=t -c user.email=t@example.com commit -qm init
chmod -R a-w "${SHA_PROJECT}/.git"
alt_server "${SHA_PROJECT}"
call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${SHA_PROJECT}/new.py")")"
check "(C15) sha256: a SHA-256 repository with no submodule takes writes" '[[ "${status}" == 204 ]]'
chmod -R u+w "${SHA_PROJECT}/.git"
git -C "${SHA_PROJECT}" update-index --add --cacheinfo "160000,$(git -C "${SHA_PROJECT}" rev-parse HEAD),zlib"
chmod -R a-w "${SHA_PROJECT}/.git"
call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${SHA_PROJECT}/blocked.py")")"
check "(C15) sha256: its gitlink refuses writes, named as a submodule in the index" '[[ "${status}" == 503 && "${body}" == *"the project has a submodule (a submodule in the index)"* && ! -e "${SHA_PROJECT}/blocked.py" ]]'
stop_last
chmod -R u+w "${SHA_PROJECT}"; rm -rf "${SHA_PROJECT}"
# git that can't answer: never taken for "nothing there".
FAKEGIT="${TMP_DIR}/fakegit"; mkdir -p "${FAKEGIT}/fails" "${FAKEGIT}/config-fails"
REAL_GIT="$(command -v git)"
printf '#!/bin/sh\nexit 1\n' >"${FAKEGIT}/fails/git"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = config ] && exit 1; done\nexec "%s" "$@"\n' "${REAL_GIT}" >"${FAKEGIT}/config-fails/git"
chmod +x "${FAKEGIT}/fails/git" "${FAKEGIT}/config-fails/git"
alt_server "${PROJECT}" PATH="${FAKEGIT}/fails:${PATH}"
call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
check "(C15) git-fails: git that can't read the index refuses writes" '[[ "${status}" == 503 && "${body}" == *"can'"'"'t be checked for submodules: git can'"'"'t read the index"* && ! -e "${PROJECT}/src/blocked.py" ]]'
call "${P_BAD}" /v1/read "$(printf '{"path":%s}' "$(jstr "${PROJECT}/src/main.py")")"
check "(C15) git-fails: a read still answers" '[[ "${status}" == 200 ]]'
stop_last
alt_server "${PROJECT}" PATH="${FAKEGIT}/config-fails:${PATH}"
call "${P_BAD}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
check "(C17) config-fails: git that can't list the configuration refuses writes" '[[ "${status}" == 503 && "${body}" == *"its git configuration can'"'"'t be read (git exited 1"* && ! -e "${PROJECT}/src/blocked.py" ]]'
stop_last

echo "== (C16) another git repository in the project: writes and commands refused, reads still answered =="
# expect_unusable LABEL WANT: a write and a command answer 503 ENOPROJECT naming WANT; read, mime and access-for-reading
# still answer.
expect_unusable() {
  local label="$1" want="$2"
  call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/blocked.py")")"
  check "${label}: a write answers 503 ENOPROJECT, naming it" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && "${body}" == *"${want}"* && ! -e "${PROJECT}/src/blocked.py" ]]'
  call "${P_PROJECT}" /v1/exec "$(printf '{"command":"touch ran-here","cwd":%s}' "$(jstr "${PROJECT}")")"
  check "${label}: a command answers 503 and doesn't run" '[[ "${status}" == 503 && "${body}" == *"${want}"* && ! -e "${PROJECT}/ran-here" ]]'
  call "${P_PROJECT}" /v1/read "$(printf '{"path":%s}' "$(jstr "${PROJECT}/src/main.py")")"
  check "${label}: a read still answers" '[[ "${status}" == 200 && "${body}" == *"print("* ]]'
  call "${P_PROJECT}" /v1/mime "$(printf '{"path":%s}' "$(jstr "${PROJECT}/src/main.py")")"
  check "${label}: mime and access-for-reading still answer" '[[ "${status}" == 200 ]] && call "${P_PROJECT}" /v1/access "$(printf "{\"path\":%s}" "$(jstr "${PROJECT}/src/main.py")")" && [[ "${status}" == 204 ]]'
  # What a server that missed it let through goes, so the next leg is judged on its own.
  rm -f "${PROJECT}/src/blocked.py" "${PROJECT}/ran-here"
}
NESTED="which a project folder doesn't support yet: git run on the host in the folder could run code the agent put in it"
nested() { expect_unusable "(C16) $1" "the project holds another git repository ($2), ${NESTED}"; }
mkdir -p "${PROJECT}/lib/.git"; nested nested-dir lib/.git; rm -rf "${PROJECT}/lib"
mkdir -p "${PROJECT}/vendor/x"; printf 'gitdir: ../../y\n' >"${PROJECT}/vendor/x/.git"; nested nested-file vendor/x/.git; rm -rf "${PROJECT}/vendor"
mkdir -p "${PROJECT}/a"; ln -s /nonexistent "${PROJECT}/a/.git"; nested nested-link a/.git; rm -rf "${PROJECT}/a"
mkdir -p "${PROJECT}/tools/.GIT"; nested nested-upper tools/.GIT; rm -rf "${PROJECT}/tools"
mkdir -p "${PROJECT}/a/b/c/d/.Git"; nested nested-deep a/b/c/d/.Git; rm -rf "${PROJECT}/a"
ZWNJ="$(printf '\342\200\214')"
mkdir -p "${PROJECT}/m/.gi${ZWNJ}t"; nested nested-ignorable "m/.gi${ZWNJ}t"; rm -rf "${PROJECT}/m"
# A folder git would use as a repository without a .git: HEAD with refs, objects or commondir, compared without case.
BARE="a folder git would use as one: it holds HEAD with refs, objects or commondir), which a project folder doesn't support yet: git run on the host in that folder could run code the agent put in it"
bare() { expect_unusable "(C16) $1" "the project holds another git repository ($2, ${BARE}"; }
mkdir -p "${PROJECT}/engine/refs"; printf 'ref: refs/heads/main\n' >"${PROJECT}/engine/HEAD"; bare nested-bare-refs engine; rm -rf "${PROJECT}/engine"
mkdir -p "${PROJECT}/engine/objects"; printf 'ref: refs/heads/main\n' >"${PROJECT}/engine/HEAD"; bare nested-bare-objects engine; rm -rf "${PROJECT}/engine"
mkdir -p "${PROJECT}/a/b/OBJECTS"; printf 'ref: refs/heads/main\n' >"${PROJECT}/a/b/head"; printf '[core]\n' >"${PROJECT}/a/b/Config"; bare nested-bare-mixed-case a/b; rm -rf "${PROJECT}/a"
# Names folded as APFS folds them, and more (NFKC): objectſ and refſ, with a long s (U+017F), are objects and refs.
mkdir -p "${PROJECT}/engine/objectſ" "${PROJECT}/engine/refſ"; printf 'ref: refs/heads/main\n' >"${PROJECT}/engine/HEAD"; bare nested-bare-long-s engine; rm -rf "${PROJECT}/engine"
mkdir -p "${PROJECT}/a/OBJECTſ"; printf 'ref: refs/heads/main\n' >"${PROJECT}/a/head"; bare nested-bare-long-s-mixed a; rm -rf "${PROJECT}/a"
mkdir -p "${PROJECT}/engine"; printf 'ref: refs/heads/main\n' >"${PROJECT}/engine/Head"; printf '../x\n' >"${PROJECT}/engine/commondir"; bare nested-bare-commondir engine; rm -rf "${PROJECT}/engine"
git init -q --bare "${PROJECT}/store.git"; bare nested-bare-real store.git; rm -rf "${PROJECT}/store.git"
# HEAD a link whose target isn't there (git reads a HEAD link as a symbolic ref).
mkdir -p "${PROJECT}/engine/objects" "${PROJECT}/engine/refs"; ln -s refs/heads/main "${PROJECT}/engine/HEAD"; bare nested-bare-head-link engine; rm -rf "${PROJECT}/engine"
# One that its own .gitignore hides from the top-level git status is found all the same.
mkdir -p "${PROJECT}/tools/objects/x"; printf 'ref: refs/heads/main\n' >"${PROJECT}/tools/HEAD"; : >"${PROJECT}/tools/objects/x/y"
printf '/HEAD\n/objects/\n/.gitignore\n' >"${PROJECT}/tools/.gitignore"
check "(C16) nested-bare-hidden: setup: the top-level git status shows none of it" '[[ -z "$(GIT_OPTIONAL_LOCKS=0 git -C "${PROJECT}" status --porcelain -- tools)" && -n "$(GIT_OPTIONAL_LOCKS=0 git -C "${PROJECT}" status --porcelain --ignored -- tools)" ]]'
bare nested-bare-hidden tools; rm -rf "${PROJECT}/tools"
# The scan's width: more than 32 folders at one level, the repository under one read after the 32nd (in the order the
# server lists them).
mkdir -p "${PROJECT}/wide"; for i in $(seq 1 40); do mkdir "${PROJECT}/wide/d${i}"; done
wide_last="$(node -e 'const e=require("fs").readdirSync(process.argv[1],{withFileTypes:true}).filter((d)=>d.isDirectory());process.stdout.write(e[e.length-1].name)' "${PROJECT}/wide")"
mkdir "${PROJECT}/wide/${wide_last}/.git"; nested nested-wide "wide/${wide_last}/.git"; rm -rf "${PROJECT}/wide"
# Not one: HEAD alone, refs and objects without HEAD, or those names at the top of the project (its own .git is there).
mkdir -p "${PROJECT}/n1" "${PROJECT}/n2/refs" "${PROJECT}/n2/objects" "${PROJECT}/objects"; : >"${PROJECT}/n1/HEAD"; : >"${PROJECT}/HEAD"
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C16) nested-bare-not: HEAD alone, refs and objects alone, or at the top: writes work" '[[ "${status}" == 204 ]]'
rm -rf "${PROJECT}/n1" "${PROJECT}/n2" "${PROJECT}/objects" "${PROJECT}/HEAD" "${PROJECT}/src/after.py"
if [[ "$(id -u)" != 0 ]]; then
  mkdir -p "${PROJECT}/private"; chmod 000 "${PROJECT}/private"
  expect_unusable "(C16) nested-unreadable" "the project can't be checked for other git repositories inside it (${PROJECT}/private can't be read (EACCES))"
  chmod 755 "${PROJECT}/private"; rmdir "${PROJECT}/private"
fi
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C16) the other repositories gone: writes work again" '[[ "${status}" == 204 ]]'
rm -f "${PROJECT}/src/after.py"

echo "== (C17) a git setting that runs or reads something in the folder =="
CONFIGURED="which a project folder doesn't support: the agent could put code there that git run on the host would run"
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
# configured LABEL WANT: writes and commands are refused naming WANT (with its place), then the fix.
configured() { expect_unusable "(C17) $1" "$2, ${CONFIGURED}; $(setting_fix "$2")"; }
# setting LABEL WANT KEY VALUE: with KEY = VALUE in .git/config, writes and commands are refused naming WANT; then unset.
setting() {
  gw config "$3" "$4"
  configured "$1" "$2"
  gw config --unset "$3"
}
setting hookspath "git runs its hooks from the folder (core.hookspath = .githooks, local configuration, set in .git/config)" core.hooksPath .githooks
setting husky "git runs its hooks from the folder (core.hookspath = .husky/_, local configuration, set in .git/config)" core.hooksPath .husky/_
setting hookspath-abs "git runs its hooks from the folder (core.hookspath = ${PROJECT}/tools/hooks, local configuration, set in .git/config)" core.hooksPath "${PROJECT}/tools/hooks"
setting hookspath-host "git runs its hooks from the folder (core.hookspath = ${HOST_PROJECT}/.githooks, local configuration, set in .git/config)" core.hooksPath "${HOST_PROJECT}/.githooks"
setting hookspath-tilde "git runs its hooks from the folder (core.hookspath = ~/game/.githooks, local configuration, set in .git/config)" core.hooksPath "~/game/.githooks"
# The host's name for the project written with "//", "/./" or "x/..", or "~/./": the same folder (#613).
HOST_PARENT="${HOST_PROJECT%/*}"; HOST_NAME="${HOST_PROJECT##*/}"
setting hookspath-host-doubleslash "git runs its hooks from the folder (core.hookspath = ${HOST_PARENT}//${HOST_NAME}/.githooks, local configuration, set in .git/config)" core.hooksPath "${HOST_PARENT}//${HOST_NAME}/.githooks"
setting hookspath-host-dotslash "git runs its hooks from the folder (core.hookspath = ${HOST_PARENT}/./${HOST_NAME}/.githooks, local configuration, set in .git/config)" core.hooksPath "${HOST_PARENT}/./${HOST_NAME}/.githooks"
setting hookspath-host-dotdot "git runs its hooks from the folder (core.hookspath = ${HOST_PARENT}/x/../${HOST_NAME}/.githooks, local configuration, set in .git/config)" core.hooksPath "${HOST_PARENT}/x/../${HOST_NAME}/.githooks"
setting hookspath-tilde-dot "git runs its hooks from the folder (core.hookspath = ~/./${HOST_NAME}/.githooks, local configuration, set in .git/config)" core.hooksPath "~/./${HOST_NAME}/.githooks"
setting hookspath-tilde-dotdot "git runs its hooks from the folder (core.hookspath = ~/x/../${HOST_NAME}/.githooks, local configuration, set in .git/config)" core.hooksPath "~/x/../${HOST_NAME}/.githooks"
setting include-host-doubleslash "git reads configuration from the folder (include.path = ${HOST_PARENT}//${HOST_NAME}/team.gitconfig, local configuration, set in .git/config)" include.path "${HOST_PARENT}//${HOST_NAME}/team.gitconfig"
setting fsmonitor-host-doubleslash "git runs a command from the folder (core.fsmonitor = ${HOST_PARENT}//${HOST_NAME}/tools/fsmon.sh, local configuration, set in .git/config)" core.fsmonitor "${HOST_PARENT}//${HOST_NAME}/tools/fsmon.sh"
# A host path whose ".." follows a link the agent made: the walk's reading (the link, then "..") is in the folder even
# where the folded text names the folder itself; the stricter reading wins (#613).
mkdir -p "${PROJECT}/sub/dir"; ln -s sub/dir "${PROJECT}/L"
setting include-host-link-dotdot "git reads configuration from the folder (include.path = ${HOST_PROJECT}/L/.., local configuration, set in .git/config)" include.path "${HOST_PROJECT}/L/.."
rm -f "${PROJECT}/L"; rm -rf "${PROJECT}/sub"
# An SSH option's value names a file in the folder (NAME=value read by its value; #613).
setting ssh-option-value "git runs a command from the folder (core.sshcommand = ssh -o IdentityAgent=./tools/agent.sock, local configuration, set in .git/config)" core.sshCommand "ssh -o IdentityAgent=./tools/agent.sock"
ln -s "${PROJECT}" "${OUTSIDE}/plink"
setting hookspath-link "git runs its hooks from the folder (core.hookspath = ${OUTSIDE}/plink/hooks, local configuration, set in .git/config)" core.hooksPath "${OUTSIDE}/plink/hooks"
rm -f "${OUTSIDE}/plink"
setting include "git reads configuration from the folder (include.path = ../shared.gitconfig, local configuration, set in .git/config)" include.path ../shared.gitconfig
setting includeif "git reads configuration from the folder (includeif.gitdir:/elsewhere/.path = ${PROJECT}/team.gitconfig, local configuration, set in .git/config)" "includeIf.gitdir:/elsewhere/.path" "${PROJECT}/team.gitconfig"
setting fsmonitor "git runs a command from the folder (core.fsmonitor = ./tools/fsmon.sh, local configuration, set in .git/config)" core.fsmonitor ./tools/fsmon.sh
setting sshcommand "git runs a command from the folder (core.sshcommand = ssh -F tools/ssh_config, local configuration, set in .git/config)" core.sshCommand "ssh -F tools/ssh_config"
setting diff-external "git runs a command from the folder (diff.external = tools/diff.sh, local configuration, set in .git/config)" diff.external tools/diff.sh
setting filter "git runs a command from the folder (filter.x.smudge = node tools/smudge.js, local configuration, set in .git/config)" filter.x.smudge "node tools/smudge.js"
setting merge "git runs a command from the folder (merge.x.driver = tools/merge.sh %O %A %B, local configuration, set in .git/config)" merge.x.driver "tools/merge.sh %O %A %B"
# Hooks set in configuration (git 2.54), the SSH signing key command, the interactive diff filter and trailer commands.
setting hook-command "git runs a command from the folder (hook.lint.command = tools/lint.sh, local configuration, set in .git/config)" hook.lint.command tools/lint.sh
setting gpg-ssh-keycommand "git runs a command from the folder (gpg.ssh.defaultkeycommand = sh tools/key.sh, local configuration, set in .git/config)" gpg.ssh.defaultKeyCommand "sh tools/key.sh"
setting interactive-difffilter "git runs a command from the folder (interactive.difffilter = tools/filter.sh, local configuration, set in .git/config)" interactive.diffFilter tools/filter.sh
setting trailer-cmd "git runs a command from the folder (trailer.sign.cmd = tools/trailer.sh, local configuration, set in .git/config)" trailer.sign.cmd tools/trailer.sh
# An alias with "!" is a shell command git runs at the top of the folder: refused whatever it says.
setting alias-shell "git runs an alias through the shell at the top of the folder (alias.t = !cd tools && sh build.sh, local configuration, set in .git/config)" alias.t '!cd tools && sh build.sh'
setting alias-plain "git runs an alias through the shell at the top of the folder (alias.lg = !git log --oneline, local configuration, set in .git/config)" alias.lg '!git log --oneline'
# A command with shell syntax beyond one simple command with plain words: its words can't be checked.
setting shell-list "${SHELLCMD} (core.pager = cd tools && sh pager.sh, local configuration, set in .git/config)" core.pager 'cd tools && sh pager.sh'
setting shell-pipe "${SHELLCMD} (core.pager = cat | less -R, local configuration, set in .git/config)" core.pager 'cat | less -R'
setting shell-assign "${SHELLCMD} (core.editor = ENV=editor.rc vi, local configuration, set in .git/config)" core.editor 'ENV=editor.rc vi'
# setting_at LABEL WANT FILE KEY VALUE: as setting, with an empty FILE at the project's top while it is set.
setting_at() { : >"${PROJECT}/$3"; setting "$1" "$2" "$4" "$5"; rm -f "${PROJECT}/$3"; }
# Words the shell would build by expansion (a word holding a $ that isn't one parameter), and $'...' quotes.
setting_at shell-ifs "${SHELLCMD} (core.pager = sh\${IFS}p.sh, local configuration, set in .git/config)" p.sh core.pager 'sh${IFS}p.sh'
setting_at shell-param-join "${SHELLCMD} (core.pager = sh \${X}p.sh, local configuration, set in .git/config)" p.sh core.pager 'sh ${X}p.sh'
setting_at shell-ansi-c "${SHELLCMD} (core.pager = sh \$'p.sh', local configuration, set in .git/config)" p.sh core.pager "sh \$'p.sh'"
setting_at shell-ansi-c-plain "${SHELLCMD} (core.pager = sh \$'p', local configuration, set in .git/config)" p core.pager "sh \$'p'"
# Each kind of shell syntax on its own (the parts earlier hand mutants took out), and single-quote joins.
setting_at shell-subshell "${SHELLCMD} (core.pager = (sh p.sh), local configuration, set in .git/config)" p.sh core.pager '(sh p.sh)'
setting_at shell-backquote "${SHELLCMD} (core.pager = less \`sh p.sh\`, local configuration, set in .git/config)" p.sh core.pager 'less `sh p.sh`'
setting_at shell-substitution "${SHELLCMD} (core.pager = less \$(sh p.sh), local configuration, set in .git/config)" p.sh core.pager 'less $(sh p.sh)'
# (The answer is JSON, so the newline comes back as \n.)
setting_at shell-newline "${SHELLCMD} (core.pager = less\\nsh p.sh, local configuration, set in .git/config)" p.sh core.pager "less"$'\n'"sh p.sh"
setting_at shell-param-default "${SHELLCMD} (core.pager = sh \${X:-p.sh}, local configuration, set in .git/config)" p.sh core.pager 'sh ${X:-p.sh}'
setting_at quote-join-single "git runs a command from the folder (core.pager = sh 'p''.sh', local configuration, set in .git/config)" p.sh core.pager "sh 'p''.sh'"
# Quotes are taken out before the words are read, as the shell joins "build"".sh" into build.sh.
: >"${PROJECT}/build.sh"
# (The answer is JSON, so the quotes in the setting come back as \".)
setting quote-join 'git runs a command from the folder (filter.x.clean = sh \"build\"\".sh\", local configuration, set in .git/config)' filter.x.clean 'sh "build"".sh"'
rm -f "${PROJECT}/build.sh"
# A $"..." quote can't be checked.
setting_at shell-locale-quote "${SHELLCMD} (core.pager = sh \$\\\"p\\\", local configuration, set in .git/config)" p core.pager 'sh $"p"'
# The one rule, where the server can see the path: an include of a link in .git to a file in the tree; a command that
# is a link in .git to a script in the tree.
printf '[user]\n\tname = t\n' >"${PROJECT}/team.gitconfig"; chmod u+w "${PROJECT}/.git"; ln -s ../team.gitconfig "${PROJECT}/.git/link.gitconfig"; chmod a-w "${PROJECT}/.git"
setting include-git-link "git reads configuration from the folder (include.path = link.gitconfig, local configuration, set in .git/config)" include.path link.gitconfig
chmod u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/link.gitconfig"; chmod a-w "${PROJECT}/.git"; rm -f "${PROJECT}/team.gitconfig"
mkdir -p "${PROJECT}/tools"; : >"${PROJECT}/tools/fsmon.sh"; chmod u+w "${PROJECT}/.git"; ln -s ../tools/fsmon.sh "${PROJECT}/.git/fsmon"; chmod a-w "${PROJECT}/.git"
setting fsmonitor-git-link "git runs a command from the folder (core.fsmonitor = .git/fsmon, local configuration, set in .git/config)" core.fsmonitor .git/fsmon
chmod u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/fsmon"; chmod a-w "${PROJECT}/.git"; rm -rf "${PROJECT}/tools"
# The repository's worktree file a link into the folder, its target not made yet (git doesn't list a file it can't read).
chmod u+w "${PROJECT}/.git"; ln -s ../wt.gitconfig "${PROJECT}/.git/config.worktree"; chmod a-w "${PROJECT}/.git"
expect_unusable "(C17) worktree-file-link" "git reads its worktree configuration from a file in the folder (.git/config.worktree, which leads to wt.gitconfig in the folder), ${CONFIGURED}; move that file out of the folder"
chmod u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/config.worktree"; chmod a-w "${PROJECT}/.git"
# On a case-insensitive disk, the folder named in another case is the folder (identity, not text).
if [[ -e "${PROJECT}/.GIT" && "${PROJECT}/.GIT" -ef "${PROJECT}/.git" ]]; then
  upper_p="$(printf '%s' "${PROJECT}" | tr '[:lower:]' '[:upper:]')"
  setting hookspath-case "git runs its hooks from the folder (core.hookspath = ${upper_p}/hooks, local configuration, set in .git/config)" core.hooksPath "${upper_p}/hooks"
fi
# The worktree's own configuration (.git/config.worktree), which git reads when extensions.worktreeConfig is on.
gw config extensions.worktreeConfig true
gw config --worktree core.hooksPath .husky/_
configured worktree-config "git runs its hooks from the folder (core.hookspath = .husky/_, worktree configuration, set in .git/config.worktree)"
# With the extension off git doesn't read that file, so neither does the check.
gw config --unset extensions.worktreeConfig
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C17) worktree-config-off: the file git doesn't read leaves the folder usable" '[[ "${status}" == 204 && -f "${PROJECT}/.git/config.worktree" ]]'
rm -f "${PROJECT}/src/after.py"; chmod u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/config.worktree"; chmod a-w "${PROJECT}/.git"
# Settings that point elsewhere, or name no file: the folder stays usable.
gw config core.hooksPath /usr/share/git-core/hooks
gw config core.fsmonitor true
gw config core.sshCommand "ssh -i ~/.ssh/id_ed25519"
gw config filter.lfs.clean "git-lfs clean -- %f"
gw config include.path "~/.gitconfig-extra"
gw config alias.st status
gw config core.pager "less -R"
gw config mergetool.y.cmd '/opt/tools/merge.sh "${LOCAL}" "$REMOTE"'
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C17) outside: settings that point outside the folder leave it usable" '[[ "${status}" == 204 ]]'
rm -f "${PROJECT}/src/after.py"
for key in core.hooksPath core.fsmonitor core.sshCommand filter.lfs.clean include.path alias.st core.pager mergetool.y.cmd; do gw config --unset "${key}"; done

echo "== (C19) the exec server and the installer read the repository's configuration alike =="
# The installer's own check (git_config_points_in and what it calls, taken from install-stack.sh) and the exec server
# give the same verdict on the same repository configuration, case by case; the system's and yours are off for both.
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
for fn in sgit is_or_under inside_or_at in_folder command_words path_word on_path_in words_point_in shell_syntax config_files config_list command_why leads_shown git_config_points_in; do
  eval "$(awk -v f="${fn}" '!on && $0 ~ "^" f "\\(\\) \\{" { if ($0 ~ /\}$/) { print; exit } on = 1 } on { print } on && /^\}$/ { exit }' "${INSTALLER}")"
  declare -F "${fn}" >/dev/null || { echo "FAIL: (C19) ${fn} can't be read from ${INSTALLER}"; FAILED=$((FAILED + 1)); }
done
eval "$(grep -E '^(SHELL_SYNTAX_RE|SHELL_PARAM_BRACED|SHELL_PARAM_SPECIAL|PLAIN_PARAM_RE)=' "${INSTALLER}")"
# parity LABEL WANT KEY VALUE [FILE...]: with KEY = VALUE in .git/config and each FILE made at the top of the project,
# the server (a write) and the installer both give WANT (accepted or refused); then all of it is undone.
parity() {
  local label="$1" want="$2" key="$3" value="$4" f server installer rc; shift 4
  for f in "$@"; do mkdir -p "$(dirname "${PROJECT}/${f}")"; : >"${PROJECT}/${f}"; done
  gw config "${key}" "${value}"
  call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/parity.py")")"
  case "${status}" in 204) server=accepted ;; 503) server=refused ;; *) server="answered ${status}" ;; esac
  rm -f "${PROJECT}/src/parity.py"
  rc=0; GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git_config_points_in "${PROJECT}" >/dev/null || rc=$?
  case "${rc}" in 0) installer=refused ;; 1) installer=accepted ;; *) installer="failed (${rc})" ;; esac
  check "(C19) parity ${label}: the server and the installer both say ${want} (server ${server}, installer ${installer})" '[[ "${server}" == "${want}" && "${installer}" == "${want}" ]]'
  gw config --unset "${key}"
  for f in "$@"; do rm -f "${PROJECT}/${f}"; done
}
parity hookspath refused core.hooksPath .githooks
parity alias-bang refused alias.lg '!git log --oneline'
parity alias-plain accepted alias.st status
parity pager-plain accepted core.pager 'less -FRX'
parity pager-pipe refused core.pager 'cat | less -R'
parity pager-names-top refused core.pager 'less p.sh' p.sh
parity program-at-top accepted core.pager 'p.sh' p.sh
parity merge-params accepted mergetool.y.cmd '/opt/tools/merge.sh "${LOCAL}" "$REMOTE"'
parity filter-quote-join refused filter.x.clean 'sh "p"".sh"' p.sh
parity hook-command refused hook.lint.command tools/lint.sh
parity gpg-ssh-keycommand refused gpg.ssh.defaultKeyCommand 'sh tools/key.sh'
parity shell-ifs refused core.pager 'sh${IFS}p.sh' p.sh
parity shell-ansi-c-plain refused core.pager "sh \$'p'" p
parity quote-join-single refused core.pager "sh 'p''.sh'" p.sh
parity alias-leading-space accepted alias.q ' !sh p.sh' p.sh
parity param-whole-words accepted mergetool.y.cmd 'code --wait --merge $REMOTE $LOCAL $BASE $MERGED'
parity credential-args accepted credential.helper '!aws codecommit credential-helper $@'
parity special-params accepted mergetool.y.cmd 'tool ${1} $* $#'
parity editor-quoted accepted core.editor "'/Applications/Sublime Text.app/Contents/SharedSupport/bin/subl' -n -w"
parity ssh-controlpath accepted core.sshCommand 'ssh -o ControlPath=~/.ssh/cm-%r@%h:%p'
parity option-value-in refused core.pager 'less --config=tools/c'
parity relative-not-made refused diff.external 'later/diff.sh'
parity shell-locale-quote refused core.pager 'sh $"p"' p

echo "== (C20) hook managers in .git/hooks: named in /v1/project, never refused =="
# Hook managers (pre-commit, lefthook, husky, lint-staged) run commands listed in files the agent can edit. The exec
# server names each, with that file, in /v1/project (hookManagers), and keeps writes and commands working.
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
# unhook: the project's .git/hooks back to git's samples only, and the managers' files gone.
unhook() {
  chmod -R u+w "${PROJECT}/.git"; find "${PROJECT}/.git/hooks" -type f ! -name '*.sample' -exec rm -f {} +; chmod -R a-w "${PROJECT}/.git"
  rm -rf "${PROJECT}/.pre-commit-config.yaml" "${PROJECT}/lefthook.yml" "${PROJECT}/package.json" "${PROJECT}/.husky" "${PROJECT}/.lintstagedrc.json" "${PROJECT}/tools" "${PROJECT}/scripts" "${PROJECT}/Makefile" "${PROJECT}/captainhook.json" "${PROJECT}/hk.pkl"
}
# hooked LABEL KIND WANT: with KIND's hooks in place, /v1/project's hookManagers is WANT (JSON) and a write still works.
hooked() {
  local hk_want="$3"
  chmod -R u+w "${PROJECT}/.git"; mkhooks "$2" "${PROJECT}"; chmod -R a-w "${PROJECT}/.git"
  call "${P_PROJECT}" /v1/project '{}'
  check "(C20) $1: /v1/project names it: ${hk_want}" '[[ "${status}" == 200 && "${body}" == *"\"hookManagers\":${hk_want},"* ]]'
  call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/hooked.py")")"
  check "(C20) $1: writes still work" '[[ "${status}" == 204 && -f "${PROJECT}/src/hooked.py" ]]'
  rm -f "${PROJECT}/src/hooked.py"
  unhook
}
call "${P_PROJECT}" /v1/project '{}'
check "(C20) git's samples only: hookManagers is empty" '[[ "${status}" == 200 && "${body}" == *"\"hookManagers\":[],"* ]]'
hooked hooks-pre-commit pre-commit '[{"manager":"pre-commit","hooks":["pre-commit"],"file":".pre-commit-config.yaml","notice":"git commit in this folder runs the commands listed in .pre-commit-config.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"}]'
hooked hooks-lefthook lefthook '[{"manager":"lefthook","hooks":["pre-commit","pre-push"],"file":"lefthook.yml","notice":"git commit and git push in this folder run the commands listed in lefthook.yml, which the agent can edit (lefthook, from .git/hooks: pre-commit, pre-push)"}]'
hooked hooks-husky4 husky4 '[{"manager":"husky","hooks":["pre-commit"],"file":"package.json","notice":"git commit in this folder runs the commands listed in package.json (its \"husky\" section), which the agent can edit (husky, from .git/hooks: pre-commit)"}]'
hooked hooks-husky husky '[{"manager":"husky","hooks":["commit-msg"],"file":".husky/commit-msg","notice":"git commit in this folder runs the commands listed in .husky/commit-msg, which the agent can edit (husky, from .git/hooks: commit-msg)"}]'
hooked hooks-lint-staged lint-staged '[{"manager":"lint-staged","hooks":["pre-commit"],"file":".lintstagedrc.json","notice":"git commit in this folder runs the commands listed in .lintstagedrc.json, which the agent can edit (lint-staged, from .git/hooks: pre-commit)"}]'
hooked hooks-sample-only sample-only '[]'
hooked hooks-pre-commit-config pre-commit-config '[{"manager":"pre-commit","hooks":["pre-commit"],"file":"tools/pc.yaml","notice":"git commit in this folder runs the commands listed in tools/pc.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"}]'
hooked hooks-npm-pre-commit npm-pre-commit '[{"manager":"pre-commit (npm)","hooks":["pre-commit"],"file":"package.json","notice":"git commit in this folder runs the commands listed in package.json (its \"pre-commit\" section), which the agent can edit (pre-commit (npm), from .git/hooks: pre-commit)"}]'
hooked hooks-yorkie yorkie '[{"manager":"yorkie","hooks":["pre-commit"],"file":"package.json","notice":"git commit in this folder runs the commands listed in package.json (its \"gitHooks\" section), which the agent can edit (yorkie, from .git/hooks: pre-commit)"}]'
hooked hooks-captainhook captainhook '[{"manager":"CaptainHook","hooks":["pre-commit"],"file":"captainhook.json","notice":"git commit in this folder runs the commands listed in captainhook.json, which the agent can edit (CaptainHook, from .git/hooks: pre-commit)"}]'
hooked hooks-hk hk '[{"manager":"hk","hooks":["pre-commit"],"file":"hk.pkl","notice":"git commit in this folder runs the commands listed in hk.pkl, which the agent can edit (hk, from .git/hooks: pre-commit)"}]'
hooked hooks-exec-script exec-script '[{"manager":"hook","hooks":["pre-commit"],"file":"scripts/pre-commit","notice":"git commit in this folder runs scripts/pre-commit, which the agent can edit (from .git/hooks: pre-commit)"}]'
hooked hooks-source-script source-script '[{"manager":"hook","hooks":["pre-commit"],"file":"scripts/hooks.sh","notice":"git commit in this folder runs scripts/hooks.sh, which the agent can edit (from .git/hooks: pre-commit)"}]'
hooked hooks-npm-test npm-test '[{"manager":"npm","hooks":["pre-commit"],"file":"package.json","notice":"git commit in this folder runs the commands listed in package.json (its \"scripts\" section), which the agent can edit (npm, from .git/hooks: pre-commit)"}]'
hooked hooks-make-check make-check '[{"manager":"make","hooks":["pre-push"],"file":"Makefile","notice":"git push in this folder runs the commands listed in Makefile, which the agent can edit (make, from .git/hooks: pre-push)"}]'
hooked hooks-plain plain '[{"manager":"hook","hooks":["pre-commit"],"file":".git/hooks/pre-commit","notice":"git commit in this folder runs .git/hooks/pre-commit, which can run files the agent can edit (from .git/hooks: pre-commit)"}]'
hooked hooks-lfs-only lfs-only '[]'
chmod -R u+w "${PROJECT}/.git"; chmod 000 "${PROJECT}/.git/hooks"
call "${P_PROJECT}" /v1/project '{}'
chmod 755 "${PROJECT}/.git/hooks"; chmod -R a-w "${PROJECT}/.git"
check "(C20) .git/hooks that can't be read: hookManagers is null" '[[ "${status}" == 200 && "${body}" == *"\"hookManagers\":null,"* ]]'
# The same notices from the installer's own check (hook_notices, from install-stack.sh), manager by manager.
for fn in first_present hook_runs hook_notices; do
  eval "$(awk -v f="${fn}" '!on && $0 ~ "^" f "\\(\\) \\{" { if ($0 ~ /\}$/) { print; exit } on = 1 } on { print } on && /^\}$/ { exit }' "${INSTALLER}")"
  declare -F "${fn}" >/dev/null || { echo "FAIL: (C19) ${fn} can't be read from ${INSTALLER}"; FAILED=$((FAILED + 1)); }
done
eval "$(grep -E '^(GIT_HOOK_NAMES|LEFTHOOK_FILES|HUSKY_FILES|LINT_STAGED_FILES|MAKE_FILES|HOOK_KINDS)=' "${INSTALLER}")"
for kind in pre-commit lefthook husky4 husky lint-staged sample-only pre-commit-config exec-script source-script npm-test make-check npm-pre-commit yorkie captainhook hk plain lfs-only; do
  chmod -R u+w "${PROJECT}/.git"; mkhooks "${kind}" "${PROJECT}"; chmod -R a-w "${PROJECT}/.git"
  call "${P_PROJECT}" /v1/project '{}'
  server="$(node -e 'process.stdout.write((JSON.parse(process.argv[1]).hookManagers ?? []).map((m) => m.notice).join("\n"))' "${body}")"
  installer="$(hook_notices "${PROJECT}")" || installer="failed"
  check "(C19) parity hooks-${kind}: the server and the installer name the same hook managers" '[[ "${server}" == "${installer}" ]]'
  unhook
done

echo "== (C21) a hook that is itself in the folder: writes and commands refused =="
# The one rule on .git/hooks and each hook in it: a hook that is a link to a file in the folder (made or not, by a
# relative path or the host's), or .git/hooks a link to a folder there, is a hook the agent could write.
HOOK_LINK="${CONFIGURED}; replace the link with a copy of what it points to, or remove it"
mkdir -p "${PROJECT}/scripts"; printf '#!/bin/sh\n' >"${PROJECT}/scripts/pre-commit"
chmod -R u+w "${PROJECT}/.git"; ln -s ../../scripts/pre-commit "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
expect_unusable "(C21) hooks-link" "git runs its hooks from the folder (.git/hooks/pre-commit leads to scripts/pre-commit in the folder), ${HOOK_LINK}"
chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; ln -s "${HOST_PROJECT}/scripts/pre-commit" "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
expect_unusable "(C21) hooks-link-host" "git runs its hooks from the folder (.git/hooks/pre-commit leads to scripts/pre-commit in the folder), ${HOOK_LINK}"
chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; ln -s ../../scripts/later "${PROJECT}/.git/hooks/pre-push"; chmod -R a-w "${PROJECT}/.git"
expect_unusable "(C21) hooks-link-dangling" "git runs its hooks from the folder (.git/hooks/pre-push leads to scripts/later in the folder), ${HOOK_LINK}"
chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-push"; mv "${PROJECT}/.git/hooks" "${PROJECT}/.git/hooks.real"; mkdir -p "${PROJECT}/githooks"; ln -s ../githooks "${PROJECT}/.git/hooks"; chmod -R a-w "${PROJECT}/.git"
expect_unusable "(C21) hooks-dir-link" "git runs its hooks from the folder (.git/hooks leads to githooks in the folder), ${HOOK_LINK}"
chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks"; mv "${PROJECT}/.git/hooks.real" "${PROJECT}/.git/hooks"; chmod -R a-w "${PROJECT}/.git"; rm -rf "${PROJECT}/githooks" "${PROJECT}/scripts"
# The host's name for the project in a link's target, written with "//", "/./" or "x/.." (#613).
for form in doubleslash dotslash dotdot; do
  case "${form}" in doubleslash) t="${HOST_PARENT}//${HOST_NAME}" ;; dotslash) t="${HOST_PARENT}/./${HOST_NAME}" ;; dotdot) t="${HOST_PARENT}/x/../${HOST_NAME}" ;; esac
  chmod -R u+w "${PROJECT}/.git"; ln -s "${t}/scripts/pc" "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
  expect_unusable "(C21) hooks-link-host-${form}" "git runs its hooks from the folder (.git/hooks/pre-commit leads to scripts/pc in the folder), ${HOOK_LINK}"
  chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
done
# A link's target is never read with "~" as the home (the kernel doesn't expand it): ~/./game/... is a folder named
# "~" beside the hook, outside the folder.
chmod -R u+w "${PROJECT}/.git"; ln -s "~/./${HOST_NAME}/scripts/pc" "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C21) hooks-link-tilde-dot: a link to ~/./... is a relative path outside the folder: usable" '[[ "${status}" == 204 ]]'
rm -f "${PROJECT}/src/after.py"; chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
# A hook that is a link into a loop of links: 40 links count as in (fail closed; #613).
ln -s "${OUTSIDE}/loop-b" "${OUTSIDE}/loop-a"; ln -s "${OUTSIDE}/loop-a" "${OUTSIDE}/loop-b"
chmod -R u+w "${PROJECT}/.git"; ln -s "${OUTSIDE}/loop-a" "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
expect_unusable "(C21) hooks-link-loop" "git runs its hooks from the folder (.git/hooks/pre-commit leads to ${OUTSIDE}/loop-"
chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"; rm -f "${OUTSIDE}/loop-a" "${OUTSIDE}/loop-b"
# A hook that is a link to a file outside the folder is not refused.
chmod -R u+w "${PROJECT}/.git"; printf '#!/bin/sh\n' >"${OUTSIDE}/hook.sh"; ln -s "${OUTSIDE}/hook.sh" "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"
call "${P_PROJECT}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${PROJECT}/src/after.py")")"
check "(C21) hooks-link-outside: a hook that is a link outside the folder leaves it usable" '[[ "${status}" == 204 ]]'
rm -f "${PROJECT}/src/after.py"; chmod -R u+w "${PROJECT}/.git"; rm -f "${PROJECT}/.git/hooks/pre-commit"; chmod -R a-w "${PROJECT}/.git"

echo "== (C18) a command already running when another repository appears is stopped =="
long_start="$(date +%s)"
curl -s -o "${TMP_DIR}/long-body" -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "$(printf '{"command":"sleep 12; echo finished","cwd":%s}' "$(jstr "${PROJECT}")")" "http://127.0.0.1:${P_PROJECT}/v1/exec" &
long_pid=$!
sleep 1
mkdir -p "${PROJECT}/later/.git"
wait "${long_pid}" || true
long_took=$(( $(date +%s) - long_start ))
long_body="$(cat "${TMP_DIR}/long-body" 2>/dev/null || true)"
check "(C18) a running command is stopped within seconds, naming the repository that appeared" '[[ "${long_body}" == *"\"error\":\"the command was stopped: the project folder isn'"'"'t usable as it is (the project holds another git repository (later/.git)"* && "$(decode <<<"${long_body}")" != *"finished"* && "${long_took}" -lt 8 ]]'
rm -rf "${PROJECT}/later"
call "${P_PROJECT}" /v1/exec "$(printf '{"command":"echo again","cwd":%s}' "$(jstr "${PROJECT}")")"
check "(C18) with it gone, commands run again" '[[ "${status}" == 200 && "${body}" == *"\"exit\":0"* ]]'

echo "== (C11) no project: nothing confined, /workspace/project reserved =="
WS2="${TMP_DIR}/workspace2"; mkdir -p "${WS2}"
start_server "${P_LEGACY}" SANDBOX_WORKSPACE="${WS2}"
call "${P_LEGACY}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${WS2}/project/x.py")")"
check "(C11) a write to /workspace/project answers 503 ENOPROJECT" '[[ "${status}" == 503 && "${body}" == *"\"code\":\"ENOPROJECT\""* && "${body}" == *"no project folder is mounted"* && ! -e "${WS2}/project" ]]'
call "${P_LEGACY}" /v1/exec "$(printf '{"command":"true","cwd":%s}' "$(jstr "${WS2}/project")")"
check "(C11) a command in /workspace/project answers ENOPROJECT, and the folder isn't made" '[[ "${status}" == 503 && "${body}" == *"ENOPROJECT"* && ! -e "${WS2}/project" ]]'
call "${P_LEGACY}" /v1/exec "$(printf '{"command":"pwd","cwd":%s}' "$(jstr "${WS2}/conv-abc123")")"
check "(C11) a conversation's folder is still made on first use" '[[ "${status}" == 200 && -d "${WS2}/conv-abc123" ]]'
call "${P_LEGACY}" /v1/write "$(printf '{"path":%s,"content":"x"}' "$(jstr "${TMP_DIR}/legacy-anywhere.txt")")"
check "(C11) without a project a write elsewhere isn't confined (the read-only root is the boundary, as before)" '[[ "${status}" == 204 && -f "${TMP_DIR}/legacy-anywhere.txt" ]]'
call "${P_LEGACY}" /v1/exec "$(printf '{"command":"echo $HOME","cwd":%s}' "$(jstr "${WS2}/conv-abc123")")"
check "(C11) without a project HOME is the workspace, as before" '[[ "$(decode <<<"${body}")" == "${WS2}"* ]]'
call "${P_LEGACY}" /v1/project '{}'
check "(C11) /v1/project says no project" '[[ "${status}" == 200 && "${body}" == *"\"project\":null"* ]]'

echo "== (C13) not as root =="
cat >"${TMP_DIR}/as-root.mjs" <<'EOF'
// Test-only: makes this process report the ids the harness asks for (no product seam).
const want = process.env.FAKE_IDS ?? "";
if (want.includes("uid")) process.getuid = () => 0;
if (want.includes("gid")) process.getgid = () => 0;
if (want.includes("groups")) process.getgroups = () => [1000, 0];
EOF
for ids in uid gid groups; do
  rc=0
  out="$(env -i PATH="${PATH}" FAKE_IDS="${ids}" SANDBOX_PORT="${P_ROOT}" SANDBOX_TOKEN_FILE="${TOKEN_FILE}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${PROJECT}" SANDBOX_MOUNTINFO="${GOOD_MOUNTS}" perl -e 'alarm shift; exec @ARGV' 10 node --import "file://${TMP_DIR}/as-root.mjs" "${SERVER}" 2>&1)" || rc=$?
  check "(C13) as ${ids} 0 the server refuses to start (exit 1), naming root" '[[ "${rc}" == 1 && "${out}" == *"refusing to start as uid or gid 0"* ]] && ! in_use "${P_ROOT}"'
done
rc=0
out="$(env -i PATH="${PATH}" SANDBOX_PORT="${P_ROOT}" SANDBOX_TOKEN_FILE="${TOKEN_FILE}" SANDBOX_PROJECT_DIR="relative/project" perl -e 'alarm shift; exec @ARGV' 10 node "${SERVER}" 2>&1)" || rc=$?
check "(C13) a relative SANDBOX_PROJECT_DIR refuses the start" '[[ "${rc}" == 1 && "${out}" == *"must be an absolute path"* ]]'

# --- The gateway's sandbox tools against the same server (#613: C1, G1-G5) ---------------------------------------
if [[ -f "${ROOT}/scripts/smoke-sandbox-confinement-gateway.mjs" ]]; then
  echo "== (C1) (G1-G5) the gateway's sandbox tools =="
  # pre-commit's hooks in .git/hooks for G5, which reads the gateway's view of the project.
  chmod -R u+w "${PROJECT}/.git"; mkhooks pre-commit "${PROJECT}"; chmod -R a-w "${PROJECT}/.git"
  gw_rc=0
  gw_out="$(PROJECT="${PROJECT}" SCRATCH="${SCRATCH}" OUTSIDE="${OUTSIDE}" TOKEN_FILE="${TOKEN_FILE}" SANDBOX_URL="http://127.0.0.1:${P_PROJECT}" HOOKS_WANT='[{"manager":"pre-commit","hooks":["pre-commit"],"file":".pre-commit-config.yaml","notice":"git commit in this folder runs the commands listed in .pre-commit-config.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"}]' node "${ROOT}/scripts/smoke-sandbox-confinement-gateway.mjs" 2>&1)" || gw_rc=$?
  unhook
  printf '%s\n' "${gw_out}"
  FAILED=$((FAILED + $(grep -c '^FAIL: ' <<<"${gw_out}" || true)))
  check "(G0) the gateway legs ran to their end" '[[ "${gw_rc}" == 0 || "${gw_out}" == *"gateway legs done"* ]] && [[ "${gw_out}" == *"gateway legs done"* ]]'
fi

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
if [[ "${SANDBOX_PER_AGENT:-0}" == "1" ]]; then echo "Per-agent mode (PJL1): every row above ran against exec servers in per-agent mode."; fi
echo "Sandbox confinement smoke passed."
completed=1
