#!/usr/bin/env bash
# The project folder (#613) on a running stack: a Linux host with a native Docker engine, the real installer from this
# checkout, real images. Not for a laptop: it builds and starts a whole stack.
#   (S1)  install with --project: the stack starts; .env holds the folder and its owner's ids
#   (S2)  docker compose config over the installer's file set: one tmpfs per target, exactly the two binds (the folder
#         read-write, its .git read-only), the sandbox's user and group, no Docker socket
#   (S3)  the sandbox, running as the folder's owner, reads its token through the gateway's group; a token left at 600
#         in a 700 folder (an install from before #613) is put right by a gateway restart
#   (S4)  git status and git diff in the sandbox over the read-only .git; a command's write to .git fails
#   (S5)  a write lands on the host owned by the folder's owner, a host edit is read back, and each path the confinement
#         must refuse is refused by it (its message, not EROFS or ENOENT)
#   (S6)  HOME, installs, caches and a long output's log: afterwards the host's git status shows only the agent's file
#   (S7)  a folder renamed while the stack is stopped: up fails, naming the path; nothing is created in its place
#   (S8)  another folder approved: the sandbox is recreated with it
#   (S9)  a bare docker compose up -d (without compose.project.yml): writes are refused ENOPROJECT, doctor fails
#   (S10) an installed skill's files at /skills/<id>/ are readable as the folder's owner (the gateway's marker stays private)
#   (S11) MINDSTONE_SANDBOX_UID=0 written into .env by hand: the sandbox refuses to start
#   (S12) a submodule the developer adds after approval: writes and commands are refused until it is gone
# The folders must be on ext4, xfs or btrfs: the installer refuses other file systems.
# Needs: SMOKE_PROJECT_USER, an existing account whose uid and gid aren't 0 or 1000 (a test user such as projtest), and
# sudo to run commands as it; this user in the docker group; network for the Console's clone (SMOKE_CONSOLE_REF, default
# main) unless SMOKE_CONSOLE_SOURCE names a checkout. The folders go under SMOKE_PROJECT_PARENT (default /srv, made with
# sudo, removed at the end). STACK_SOURCE (default this checkout) builds another copy (the stack mutation check does).
# Exit 0: passed. Anything else: a check failed, or a requirement is missing (never a skip).
# shellcheck disable=SC2016
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STACK_SOURCE="${STACK_SOURCE:-${ROOT}}"
U="${SMOKE_PROJECT_USER:-}"
FAILED=0
completed=""
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
}
need() { echo "FAIL: (S0) $1" >&2; exit 1; }
[[ "$(uname -s)" == Linux ]] || need "this runs on a Linux host with a native Docker engine"
[[ -n "${U}" ]] || need "SMOKE_PROJECT_USER isn't set: name an existing account whose uid and gid aren't 0 or 1000"
UID_U="$(id -u "${U}" 2>/dev/null)" || need "no account ${U}"
GID_U="$(id -g "${U}")"
[[ "${UID_U}" != 0 && "${UID_U}" != 1000 && "${GID_U}" != 0 && "${GID_U}" != 1000 ]] || need "${U} is ${UID_U}:${GID_U}; its uid and gid must not be 0 or 1000"
sudo -n -u "${U}" true 2>/dev/null || need "sudo -u ${U} needs a password here"
docker info >/dev/null 2>&1 || need "docker info failed"
as_u() { sudo -n -u "${U}" -H "$@"; }
hostgit() { as_u git -C "$1" -c core.fsmonitor=false -c core.hooksPath=/dev/null --no-pager "${@:2}"; }

BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 93)); GPORT=$((BASE + 94))
NAME="msaprojsmoke$$"
INSTALL="$(mktemp -d "${HOME}/mindstone-project-stack.XXXXXX")"
PARENT="${SMOKE_PROJECT_PARENT:-/srv}/mindstone-project-smoke.$$"
cleanup() {
  local status=$?
  (cd "${INSTALL}" && docker compose -p "${NAME}" --profile ollama down --volumes --remove-orphans >/dev/null 2>&1) || true
  docker image ls --format '{{.Repository}}' | grep "^${NAME}-" | xargs -r docker image rm -f >/dev/null 2>&1 || true
  sudo -n rm -rf "${PARENT}" || true
  rm -rf "${INSTALL}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT

# --- The folders, made by the test user ------------------------------------------------------------------------------
sudo -n mkdir -p "${PARENT}" && sudo -n chown "${UID_U}:${GID_U}" "${PARENT}" && sudo -n chmod 755 "${PARENT}"
GAME="${PARENT}/game"; GAME2="${PARENT}/game2"
for d in "${GAME}" "${GAME2}"; do
  as_u bash -c 'set -e; mkdir -p "$1/src"; cd "$1"; git -c init.defaultBranch=main init -q; printf "score = 0\n" > src/main.py; ln -s /etc out; git add -A; git -c user.name=t -c user.email=t@example.com commit -qm init' _ "${d}"
done
GITCONFIG_SUM="$(as_u sha256sum "${GAME}/.git/config" | cut -d' ' -f1)"

console_args=(--console-ref "${SMOKE_CONSOLE_REF:-main}")
[[ -z "${SMOKE_CONSOLE_SOURCE:-}" ]] || console_args=(--console-source "${SMOKE_CONSOLE_SOURCE}")
# --no-agent-sandboxes (#396, plan v2.2 2.24 D8): this smoke checks the shared sandbox's project folder (S2 reads the
# shared sandbox and finds no docker.sock in the config), so per-agent sandboxes are never set up here, on any engine.
install() { # install ARGS...: the real installer from STACK_SOURCE; sets out and rc
  rc=0
  out="$(env -u MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT="${NAME}" bash "${STACK_SOURCE}/install-stack.sh" --dir "${INSTALL}" --source "${STACK_SOURCE}" "${console_args[@]}" --without-updater --admin-email smoke@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" --no-agent-sandboxes "$@" </dev/null 2>&1)" || rc=$?
}
files() { local f a=(-f "${INSTALL}/compose.yml"); for f in compose.override.yml compose.project.yml compose.project-caseless.yml; do [[ ! -f "${INSTALL}/${f}" ]] || a+=(-f "${INSTALL}/${f}"); done; printf '%s\n' "${a[@]}"; }
dc() { local a=(); while IFS= read -r line; do a+=("${line}"); done < <(files); (cd "${INSTALL}" && docker compose --project-directory "${INSTALL}" "${a[@]}" "$@"); }
value() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print }' "${INSTALL}/.env"; }
# sbx ENDPOINT JSON: the exec server's answer, asked from the gateway's container with the sandbox token: "STATUS BODY".
sbx() { dc exec -T -e EP="$1" -e BODY="$2" gateway node -e '
const token = require("fs").readFileSync(process.env.MINDSTONE_SANDBOX_TOKEN_FILE, "utf8").trim();
fetch("http://sandbox:8080" + process.env.EP, { method: "POST", headers: { authorization: "Bearer " + token, "content-type": "application/json" }, body: process.env.BODY })
  .then(async (r) => { const t = await r.text(); let o = ""; if (process.env.EP === "/v1/exec") { for (const l of t.split("\n")) { if (!l) continue; const m = JSON.parse(l); if (m.o) o += Buffer.from(m.o, "base64").toString(); else if (m.exit !== undefined) o += "\n[exit " + m.exit + "]"; } } console.log(r.status + " " + (o || t)); }, (e) => console.log("000 " + e.message));' 2>&1; }
js() { node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$1"; }
wait_sandbox() { for _ in $(seq 1 60); do [[ "$(sbx /v1/project '{}' | cut -d' ' -f1)" == 200 ]] && return 0; sleep 2; done; return 1; }

echo "== (S1) install with --project =="
install --project "${GAME}"
check "(S1) the installer finishes" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
check "(S1) .env holds the folder and its owner's ids (${UID_U}:${GID_U}), on a native engine" '[[ "$(value MINDSTONE_PROJECT_DIR)" == "${GAME}" && "$(value MINDSTONE_SANDBOX_UID)" == "${UID_U}" && "$(value MINDSTONE_SANDBOX_GID)" == "${GID_U}" && "${out}" == *"(native-linux engine)"* ]]'
check "(S1) .env records the folder's engine class, device and inode" '[[ "$(value MINDSTONE_PROJECT_ID)" == "native-linux:$(stat -c %d:%i "${GAME}")" ]]'
wait_sandbox || true

echo "== (S2) the composed configuration =="
cfg="$(dc config --format json --no-env-resolution 2>/dev/null || true)"
s2="$(GAME="${GAME}" EXPECT_USER="${UID_U}:${GID_U}" node -e '
const c = JSON.parse(require("fs").readFileSync(0, "utf8")); const s = c.services.sandbox; const out = [];
const targets = (s.tmpfs || []).map((t) => String(t).split(":")[0]);
out.push(new Set(targets).size === targets.length && ["/tmp", "/workspace", "/scratch"].every((t) => targets.includes(t)) ? "tmpfs-ok" : "tmpfs-bad " + targets.join(","));
const binds = (s.volumes || []).filter((v) => v.type === "bind");
const want = [[process.env.GAME, "/workspace/project", false], [process.env.GAME + "/.git", "/workspace/project/.git", true]];
out.push(binds.length === 2 && want.every(([src, dst, ro]) => binds.some((b) => b.source === src && b.target === dst && Boolean(b.read_only) === ro && b.bind && b.bind.create_host_path === false)) ? "binds-ok" : "binds-bad " + JSON.stringify(binds));
out.push(s.user === process.env.EXPECT_USER ? "user-ok" : "user-bad " + s.user);
out.push(JSON.stringify(s.group_add) === JSON.stringify(["1000"]) ? "group-ok" : "group-bad " + JSON.stringify(s.group_add));
out.push(s.read_only === true && JSON.stringify(s.cap_drop) === "[\"ALL\"]" ? "limits-ok" : "limits-bad");
out.push(JSON.stringify(c).includes("docker.sock") ? "socket-bad" : "socket-ok");
console.log(out.join(" "));' <<<"${cfg}" 2>&1 || true)"
for part in tmpfs binds user group limits socket; do check "(S2) ${part}: ${s2}" '[[ " ${s2} " == *" ${part}-ok "* ]]'; done

echo "== (S3) the token through the gateway's group =="
check "(S3) the sandbox, as ${UID_U}:${GID_U}, reads its token (it answers an authorized call)" '[[ "$(sbx /v1/project "{}")" == "200 "*"\"uid\":${UID_U},\"gid\":${GID_U}"* ]]'
dc exec -T gateway sh -c 'chmod 600 "$MINDSTONE_SANDBOX_TOKEN_FILE" && chmod 700 "$(dirname "$MINDSTONE_SANDBOX_TOKEN_FILE")"' >/dev/null 2>&1 || true
dc restart gateway >/dev/null 2>&1 || true
sleep 5
modes="$(dc exec -T gateway sh -c 'stat -c %a "$MINDSTONE_SANDBOX_TOKEN_FILE" "$(dirname "$MINDSTONE_SANDBOX_TOKEN_FILE")"' 2>/dev/null | tr '\n' ' ')"
check "(S3) a 600 token in a 700 folder is 640 in 750 after a gateway restart (${modes})" '[[ "${modes}" == "640 750 " ]]'
wait_sandbox || true
check "(S3) and the sandbox still reads it" '[[ "$(sbx /v1/project "{}")" == "200 "* ]]'

echo "== (S4) git in the sandbox over the read-only .git =="
as_u bash -c 'printf "score = 1\n" > "$1/src/main.py"' _ "${GAME}"
r="$(sbx /v1/exec '{"command":"git status --porcelain && git diff --stat","cwd":"/workspace/project"}')"
check "(S4) git status and git diff run and see the developer's change" '[[ "${r}" == "200 "*" M src/main.py"*"src/main.py | 2"*"[exit 0]"* ]]'
r="$(sbx /v1/exec '{"command":"echo \"[core] fsmonitor = x\" >> .git/config; mkdir -p .git/hooks && echo x > .git/hooks/pre-commit","cwd":"/workspace/project"}')"
check "(S4) a command's write to .git fails, and the host's .git/config is unchanged" '[[ "${r}" != *"[exit 0]"* && "$(as_u sha256sum "${GAME}/.git/config" | cut -d" " -f1)" == "${GITCONFIG_SUM}" && ! -e "${GAME}/.git/hooks/pre-commit" ]]'
as_u git -C "${GAME}" checkout -q -- src/main.py

echo "== (S5) writes land as the folder's owner; the paths the confinement must refuse are refused =="
r="$(sbx /v1/write '{"path":"/workspace/project/src/agent.py","content":"print(1)\n"}')"
check "(S5) a write lands on the host, owned by ${UID_U}:${GID_U}" '[[ "${r}" == "204 "* && "$(stat -c %u:%g "${GAME}/src/agent.py" 2>/dev/null)" == "${UID_U}:${GID_U}" ]]'
as_u bash -c 'printf "# the developer was here\n" >> "$1/src/agent.py"' _ "${GAME}"
check "(S5) the developer's edit is read back" '[[ "$(sbx /v1/read "{\"path\":\"/workspace/project/src/agent.py\"}")" == *"the developer was here"* ]]'
check "(S5) the developer deletes the agent's file without sudo" 'as_u cp "${GAME}/src/agent.py" "${GAME}/src/agent-copy.py" && as_u rm "${GAME}/src/agent-copy.py"'
for path in /workspace/project/../x /workspace/x /etc/x /home/x /workspace/project/out/x /workspace/project/.git/config /workspace/project/.GIT/config; do
  for ep in write mkdir access; do
    case "${ep}" in write) body="{\"path\":$(js "${path}"),\"content\":\"x\"}" ;; mkdir) body="{\"path\":$(js "${path}")}" ;; access) body="{\"path\":$(js "${path}"),\"write\":true}" ;; esac
    r="$(sbx "/v1/${ep}" "${body}")"
    check "(S5) /v1/${ep} ${path}: refused by the confinement" '[[ "${r}" == "403 "*"sandbox confinement: "*"\"code\":\"EOUTSIDE\""* ]]'
  done
done
check "(S5) the sandbox holds no /workspace/x" '[[ "$(sbx /v1/exec "{\"command\":\"test -e /workspace/x\",\"cwd\":\"/workspace/project\"}")" == *"[exit 1]"* ]]'

echo "== (S6) nothing of ours lands in the repository =="
sbx /v1/exec '{"command":"python3 -m venv ~/venv && npm config set fund false && mkdir -p ~/.cache/pip ~/.local/bin && touch ~/.cache/pip/x && seq 1 100000","cwd":"/workspace/project","timeoutSeconds":300}' >/dev/null
porcelain="$(hostgit "${GAME}" status --porcelain --ignored | tr '\n' ' ')"
check "(S6) the host's git status lists only the agent's own file (${porcelain})" '[[ "${porcelain}" == "?? src/agent.py " ]]'

echo "== (S10) skills' files readable as the folder's owner =="
# A skill with a file of its own, built from a folder and installed with the CLI in the gateway's container (as
# smoke-sandbox.sh's D3 does on the host); the gateway publishes it to /skills within a tick. The gateway's own marker
# at the top of /skills stays private to it (600): what the sandbox reads is the skill's folder.
dc exec -T gateway sh -c 'd="$(mktemp -d)" && mkdir -p "$d/files/references" \
  && printf "# Project skill\nRead references/x.md.\n" >"$d/SKILL.md" \
  && printf "{\"id\":\"proj-skill\",\"label\":\"Project skill\",\"description\":\"A skill with a file, for the project folder stack smoke\"}\n" >"$d/skill.json" \
  && printf "SKILL-FILE-MARK\n" >"$d/files/references/x.md" \
  && ./scripts/mindstone skill build --from-dir "$d" >/dev/null && ./scripts/mindstone skill install proj-skill >/dev/null' >/dev/null 2>&1 || true
for _ in $(seq 1 20); do
  [[ "$(sbx /v1/exec '{"command":"test -e /skills/proj-skill/references/x.md && echo PUBLISHED","cwd":"/workspace/project"}')" == *PUBLISHED* ]] && break
  sleep 0.5
done
check "(S10) /skills can be listed and read" '[[ "$(sbx /v1/exec "{\"command\":\"ls -a /skills >/dev/null && cat /skills/proj-skill/SKILL.md /skills/proj-skill/references/x.md\",\"cwd\":\"/workspace/project\"}")" == *"SKILL-FILE-MARK"*"[exit 0]"* ]]'

echo "== (S7) a renamed folder makes up fail loudly =="
dc stop >/dev/null 2>&1 || true
sudo -n mv "${GAME}" "${GAME}.moved"
rc7=0; out7="$(dc up -d 2>&1)" || rc7=$?
check "(S7) up fails and names the folder; nothing is created in its place" '[[ "${rc7}" != 0 && "${out7}" == *"${GAME}"* && ! -e "${GAME}" ]]'
sudo -n mv "${GAME}.moved" "${GAME}"
dc up -d >/dev/null 2>&1 || true
wait_sandbox || true

echo "== (S8) another folder: the sandbox is recreated with it =="
before_id="$(dc ps -q sandbox)"
install --project "${GAME2}"
after_id="$(dc ps -q sandbox)"
mount_src="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace/project"}}{{.Source}}{{end}}{{end}}' "${after_id}" 2>/dev/null || true)"
check "(S8) the sandbox was recreated and mounts the new folder" '[[ "${rc}" == 0 && -n "${after_id}" && "${after_id}" != "${before_id}" && "${mount_src}" == "${GAME2}" ]]'

echo "== (S9) a bare docker compose up -d, without the installer's files =="
(cd "${INSTALL}" && docker compose up -d --force-recreate sandbox >/dev/null 2>&1) || true
wait_sandbox || true
r="$(sbx /v1/write '{"path":"/workspace/project/x.py","content":"x"}')"
check "(S9) a write to /workspace/project is refused ENOPROJECT" '[[ "${r}" == "503 "*"ENOPROJECT"* ]]'
doc="$(dc exec -T gateway ./scripts/mindstone doctor 2>&1 || true)"
check "(S9) doctor fails sandbox.project, naming the installer's files" '[[ "${doc}" == *"[fail] sandbox.project"*"doesn'"'"'t have it mounted"* ]]'
install
wait_sandbox || true

echo "== (S11) a uid of 0 written into .env by hand =="
sed -i 's/^MINDSTONE_SANDBOX_UID=.*/MINDSTONE_SANDBOX_UID=0/' "${INSTALL}/.env"
dc up -d sandbox >/dev/null 2>&1 || true
sleep 8
logs="$(dc logs sandbox 2>&1 | tail -n 20)"
check "(S11) the sandbox refuses to start as uid 0" '[[ "${logs}" == *"refusing to start as uid or gid 0"* && "$(sbx /v1/project "{}" | cut -d" " -f1)" != 200 ]]'
install

echo "== (S12) a submodule added after approval =="
wait_sandbox || true
as_u git -C "${GAME2}" -c protocol.file.allow=always submodule add -q "${GAME}" lib >/dev/null 2>&1 || true
r="$(sbx /v1/write '{"path":"/workspace/project/src/after-sub.py","content":"x"}')"
check "(S12) with a submodule in the folder, a write is refused, naming it" '[[ "${r}" == "503 "*"the project has a submodule"* && ! -e "${GAME2}/src/after-sub.py" ]]'
r="$(sbx /v1/exec '{"command":"touch ran-here","cwd":"/workspace/project"}')"
check "(S12) and so is a command" '[[ "${r}" == "503 "* && ! -e "${GAME2}/ran-here" ]]'
rc=0; out="$(env -u MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT="${NAME}" bash "${STACK_SOURCE}/install-stack.sh" --dir "${INSTALL}" --source "${STACK_SOURCE}" "${console_args[@]}" --without-updater --admin-email smoke@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" --no-agent-sandboxes </dev/null 2>&1)" || rc=$?
check "(S12) a re-run of the installer refuses the folder now" '[[ "${rc}" != 0 && "${out}" == *"this repository has submodules, which a project folder doesn'"'"'t support yet"* ]]'

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Project folder stack smoke passed. Run smoke-sandbox.sh and smoke-egress-stack.sh next, unchanged, as regressions."
completed=1
