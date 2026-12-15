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
#   (C12)    the project or its read-only .git not mounted as expected: every write and command answers ENOPROJECT
#   (C13)    the server refuses to start as uid 0 or gid 0
#   (C14)    git status and git diff work against a read-only .git (GIT_OPTIONAL_LOCKS=0)
#   (C1) (G1-G4) the gateway's own sandbox tools against the same server: see the second half
# SERVER (default sandbox/server.mjs) runs another copy (the mutation check does). Ports: base+86 to base+89.
# Exit 0: passed. Exit 2: SKIP, a port it needs is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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

start_server() { # start_server PORT [ENV=VALUE...]
  local port="$1"; shift
  env -i PATH="${PATH}" SANDBOX_PORT="${port}" SANDBOX_TOKEN_FILE="${TOKEN_FILE}" "$@" node "${SERVER}" >"${TMP_DIR}/server-${port}.log" 2>&1 &
  PIDS+=("$!")
  for _ in $(seq 1 100); do curl -fs "http://127.0.0.1:${port}/health" >/dev/null 2>&1 && return 0; sleep 0.05; done
  echo "the exec server on ${port} did not start: $(cat "${TMP_DIR}/server-${port}.log")" >&2; exit 1
}
# call PORT ENDPOINT JSON: sets status and body.
call() {
  status="$(curl -s -o "${TMP_DIR}/body" -w '%{http_code}' -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "$3" "http://127.0.0.1:$1$2")" || status=000
  body="$(cat "${TMP_DIR}/body")"
}
jstr() { node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$1"; }

start_server "${P_PROJECT}" SANDBOX_WORKSPACE="${WS}" SANDBOX_PROJECT_DIR="${PROJECT}" SANDBOX_SCRATCH_DIR="${SCRATCH}" SANDBOX_TMP_DIR="${TMPD}" SANDBOX_MOUNTINFO="${GOOD_MOUNTS}"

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
  kill "${PIDS[${#PIDS[@]}-1]}"; wait "${PIDS[${#PIDS[@]}-1]}" 2>/dev/null || true
}
bad_server no-project "is not a mount point" "/ ro" "${WS} rw" "${PROJECT}/.git ro"
bad_server no-git "is not mounted on its own" "/ ro" "${WS} rw" "${PROJECT} rw"
bad_server git-rw "is mounted read-write" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.git rw,relatime"
# A case-insensitive folder whose other spellings of .git aren't bound read-only: here, .git itself made
# writable again stands in for a spelling that reaches it through the read-write project mount.
chmod u+w "${PROJECT}/.git"
bad_server git-writable "can be written" "/ ro" "${WS} rw" "${PROJECT} rw" "${PROJECT}/.git ro"
chmod a-w "${PROJECT}/.git"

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

echo "== (C13) never as root =="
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

# --- The gateway's sandbox tools against the same server (#613: C1, G1-G4) ---------------------------------------
if [[ -f "${ROOT}/scripts/smoke-sandbox-confinement-gateway.mjs" ]]; then
  echo "== (C1) (G1-G4) the gateway's sandbox tools =="
  gw_rc=0
  gw_out="$(PROJECT="${PROJECT}" SCRATCH="${SCRATCH}" OUTSIDE="${OUTSIDE}" TOKEN_FILE="${TOKEN_FILE}" SANDBOX_URL="http://127.0.0.1:${P_PROJECT}" node "${ROOT}/scripts/smoke-sandbox-confinement-gateway.mjs" 2>&1)" || gw_rc=$?
  printf '%s\n' "${gw_out}"
  FAILED=$((FAILED + $(grep -c '^FAIL: ' <<<"${gw_out}" || true)))
  check "(G0) the gateway legs ran to their end" '[[ "${gw_rc}" == 0 || "${gw_out}" == *"gateway legs done"* ]] && [[ "${gw_out}" == *"gateway legs done"* ]]'
fi

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Sandbox confinement smoke passed."
completed=1
