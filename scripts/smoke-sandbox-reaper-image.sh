#!/usr/bin/env bash
# The exec server's stray reaper in the sandbox image (#659, #848). Needs Docker. The reaper acts only inside its own
# container (rule 0 in sandbox/reap.mjs): the server reaps when it is PID 1 of its process namespace, or when its parent
# is PID 1 and PID 1 is docker-init or tini, and logs one line saying which, or "reaping off". The legs that need a
# reaping server run here, in the image, run as the stack runs it (uid 1000, read-only root, no capabilities, no new
# privileges). Anyone running their own sandbox container should use `--init`: without it the server is PID 1, still
# reaps, but doesn't collect the processes it adopts (I1 counts a zombie as gone for that reason).
#   I1   no --init: controls: PID 1's command line is the server (its comm is Node's MainThread) and the log says "reaping on (PID 1 of this process namespace)".
#        Then: L1 a command's setsid stray is reaped; L1b so is one whose parent dies in the group kill; L1c so is a
#        three-deep tree in a session of its own; L5 an orphan started after the server, before the command (a
#        `docker exec` shell's setsid child, adopted by PID 1 once the shell exits), is reaped; L6 a long command's
#        `timeout` is kept while it runs when a short command ends, and L6b reaped once it has ended; DX1 a `docker
#        exec` process started before a command, and DX2 one started during a command, are kept.
#   I2   --init: controls: /proc/1/comm is docker-init and the log says "reaping on (a child of docker-init, which is
#        PID 1)". Then the same legs as I1.
#   I3   --init, the server started by a bash entrypoint (its parent isn't PID 1): the log says "reaping off" with a
#        parent other than 1, and a command's setsid stray is still running after it.
#   I4   host-analog: a container whose PID 1 is bash runs part 3 of scripts/smoke-sandbox-reaper.sh (the host rows)
#        from a read-only mount of this checkout. PID 1 isn't an init, so the server must log "reaping off" and leave
#        the decoy running. This is where a server mutant that turns reaping on is judged against the host rows without
#        a shared host's processes in reach (scripts/smoke-sandbox-reaper-mutation.sh, SANDBOX_REAPER_MUTATION_DOCKER=1).
#   H4   on a Linux Docker host: the committed server run on the host, then a container started as the same uid
#        (`sleep 600`, its process adopted by a root-owned shim started after the server); a command runs and ends, and
#        the container is still running with no exit code. Before the server starts, H4 refuses a tree that isn't a git
#        checkout and local changes under sandbox/ or to the gate's scripts (this one and smoke-sandbox-reaper.sh). It then
#        runs part 2 of the reaper smoke for this checkout's server (the caller's SERVER, REAP_MODULE and
#        SANDBOX_REAPER_SYNTHETIC_ONLY cleared) and needs its 9 F rows ok: F4 fails a server that logs "reaping off" and
#        reaps anyway, without anything signaled. Then the server must log "reaping off" before its
#        command, or it is stopped before any command is sent.
#
# Each run has an id (MINDSTONE_SMOKE_RUN_ID, a lane's name say, plus a random suffix). The image and every container
# carry the label mindstone.smoke.run=<id>, and cleanup removes only containers it started (by the ids docker returned)
# and only an image with that label; the shared build cache is left alone. Every container gets --memory 512m,
# --pids-limit 256 and --stop-timeout 5, since containers run outside the caller's resource limits. The build runs
# under `timeout 900`. I4's smoke runs under `timeout -k 5 540` inside its container (PID 1 there is bash, which ignores
# a TERM the docker client forwards), and its docker client under `timeout -k 15 600`. The other rows' containers are
# detached and have no time bound of their own: each row removes its container, and cleanup removes any left. A TERM
# to the script runs cleanup once the step running at that moment returns.
#
# SANDBOX_SERVER_DIR: a folder holding a server.mjs and reap.mjs to run instead of the image's (mounted read-only over
# /opt/mindstone-sandbox for I1 to I3, and as the host-analog smoke's SERVER in I4). H4 runs only the unmodified server.
# SANDBOX_REAPER_IMAGE_ROWS picks rows (default "I1 I2 I3 I4 H4"). Ports: base+90 (MINDSTONE_SMOKE_PORT_BASE).
# Exit 0: every row that ran passed. Exit 2: SKIP (no Docker, or the port is in use). Anything else: failed.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
ROWS="${SANDBOX_REAPER_IMAGE_ROWS:-I1 I2 I3 I4 H4}"
has_row() { [[ " ${ROWS} " == *" $1 "* ]]; }
MUT_DIR="${SANDBOX_SERVER_DIR:-}"
echo "== Sandbox stray reaper image smoke (#659, #848): ${ROWS} =="
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then echo "SKIP: Docker isn't available here; the image rows (${ROWS}) were not run."; exit 2; fi
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
PORT=$((BASE + 90))
if in_use "${PORT}"; then echo "SKIP: port ${PORT} is in use on this machine; the image rows were not run." >&2; exit 2; fi
if [[ -n "${MUT_DIR}" ]]; then MUT_DIR="$(cd "${MUT_DIR}" && pwd)"; [[ -f "${MUT_DIR}/server.mjs" && -f "${MUT_DIR}/reap.mjs" ]] || { echo "SANDBOX_SERVER_DIR needs server.mjs and reap.mjs" >&2; exit 1; }; fi

# One id per run: the caller's prefix (MINDSTONE_SMOKE_RUN_ID, a lane's name, say) and a random suffix. The image and
# every container carry it as a label (containers also inherit it from the image), and cleanup removes only what
# carries it: containers by the ids docker returned, the image by its tag once its label matches. The build cache is
# shared and is left alone.
RUN_PREFIX="$(printf '%s' "${MINDSTONE_SMOKE_RUN_ID:-local}" | tr -c 'a-zA-Z0-9.-' '-' | cut -c1-40)"
RUN_ID="${RUN_PREFIX}-$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')"
LABELS=(--label mindstone.smoke=sandbox-reaper-image --label "mindstone.smoke.run=${RUN_ID}")
# Every container runs under the Docker daemon, outside the caller's resource limits, so each gets its own.
LIMITS=(--memory 512m --pids-limit 256 --stop-timeout 5)
IMAGE="mindstone-reaper-smoke:${RUN_ID}"
echo "run id ${RUN_ID} (label mindstone.smoke.run=${RUN_ID})"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-reaper-image.XXXXXX")"
CONTAINERS=() # container ids, recorded only once docker run has returned one
HOST_PIDS=()
completed=""
labeled_ours() { [[ "$(docker inspect -f '{{index .Config.Labels "mindstone.smoke.run"}}' "$1" 2>/dev/null)" == "${RUN_ID}" ]]; }
remove_ours() { if [[ -n "$1" ]] && labeled_ours "$1"; then docker rm -f "$1" >/dev/null 2>&1 || true; fi; }
cleanup() {
  local status=$?
  for c in ${CONTAINERS[@]+"${CONTAINERS[@]}"}; do remove_ours "${c}"; done
  [[ ! -s "${TMP_DIR}/i4.cid" ]] || remove_ours "$(cat "${TMP_DIR}/i4.cid")"
  for pid in ${HOST_PIDS[@]+"${HOST_PIDS[@]}"}; do kill -9 "${pid}" >/dev/null 2>&1 || true; done
  if [[ "$(docker image inspect -f '{{index .Config.Labels "mindstone.smoke.run"}}' "${IMAGE}" 2>/dev/null)" == "${RUN_ID}" ]]; then
    docker rmi "${IMAGE}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TMP_DIR}"
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
trap 'exit 143' TERM # a timeout's TERM still runs cleanup
trap 'exit 130' INT
TOKEN="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
printf '%s\n' "${TOKEN}" >"${TMP_DIR}/token"
chmod 644 "${TMP_DIR}/token" # read by uid 1000 in the container
timeout 900 docker build -q "${LABELS[@]}" -f sandbox/Dockerfile -t "${IMAGE}" . >/dev/null
TAG=$((RANDOM % 9000 + 1000))

FAILED=0
check() {
  if eval "$2"; then echo "ok $1"; return 0; fi
  echo "FAIL $1"
  FAILED=$((FAILED + 1))
}
EXEC_CWD="/workspace" # the container's; H4's host server gets a folder of its own
call_exec() { # call_exec COMMAND: the NDJSON response, decoded output lines then the result line
  local body
  body="$(node -e 'process.stdout.write(JSON.stringify({ command: process.argv[1], cwd: process.argv[2] }))' "$1" "${EXEC_CWD}")"
  curl -s -m 30 -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "${body}" "http://127.0.0.1:${PORT}/v1/exec" \
    | node -e 'let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => { for (const l of s.split("\n").filter(Boolean)) { const v = JSON.parse(l); if (v.o) process.stdout.write(Buffer.from(v.o, "base64")); else if (!v.k) console.log(JSON.stringify(v)); } });'
}
wait_health() { # wait_health WHAT: up to 30 s
  for _ in $(seq 1 300); do curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.1; done
  echo "the exec server did not answer (${1})" >&2
  return 1
}
port_free() { for _ in $(seq 1 100); do in_use "${PORT}" || return 0; sleep 0.05; done; echo "port ${PORT} still in use" >&2; return 1; }
# sandbox ROW [docker run options...] [-- command...]: a sandbox container as the stack runs it, the server on PORT.
# Sets CTR to its id.
sandbox() {
  local name="mindstone-reaper-$1-${RUN_ID}" opts=() cmd=() mount=() id
  shift
  while [[ $# -gt 0 && "$1" != "--" ]]; do opts+=("$1"); shift; done
  if [[ "${1:-}" == "--" ]]; then shift; cmd=("$@"); fi
  [[ -z "${MUT_DIR}" ]] || mount=(-v "${MUT_DIR}:/opt/mindstone-sandbox:ro")
  id="$(docker run -d --name "${name}" "${LABELS[@]}" "${LIMITS[@]}" -u 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp --tmpfs /workspace:uid=1000,gid=1000,exec -v "${TMP_DIR}/token:/run/mindstone-sandbox/token:ro" \
    -p "127.0.0.1:${PORT}:8080" ${mount[@]+"${mount[@]}"} ${opts[@]+"${opts[@]}"} "${IMAGE}" ${cmd[@]+"${cmd[@]}"})" \
    || { echo "docker run failed for ${name}" >&2; remove_ours "${name}"; return 1; } # one created but not started
  CONTAINERS+=("${id}")
  CTR="${id}"
  wait_health "${name}"
}
stop_sandbox() { remove_ours "$1"; port_free; }
# Observers, as root in the container (as scripts/smoke-sandbox.sh observes): read-only looks at /proc.
CTR=""
cx() { docker exec -u 0 "${CTR}" "$@"; }
# alive_in PID ARGS: PID runs in the container with exactly that command line, not a zombie.
alive_in() { cx sh -c 'exec 2>/dev/null; c=$(tr "\0" " " <"/proc/$1/cmdline") || exit 1; st=$(cut -d")" -f2- <"/proc/$1/stat" | awk "{print \$1}"); [ "$c" = "$2 " ] && [ "$st" != Z ]' _ "$1" "$2"; }
gone_in() { local i; for ((i = 0; i < $3 * 10; i++)); do alive_in "$1" "$2" || return 0; sleep 0.1; done; return 1; }
# field_in PID N: field N (3 to 9) of /proc/PID/stat in the container.
field_in() { cx sh -c 'n=$2; s=$(cat "/proc/$1/stat") || exit 1; s=${s##*) }; set -- $s; eval echo "\${$((n - 2))}"' _ "$1" "$2"; }
pid_in() { cx sh -c 'for d in /proc/[0-9]*; do [ "$(tr "\0" " " < $d/cmdline 2>/dev/null)" = "$1 " ] && { echo ${d#/proc/}; exit 0; }; done; exit 1' _ "$1"; }
cmdline_of_1() { cx sh -c 'tr "\0" " " </proc/1/cmdline'; }
logs_have() { docker logs "${CTR}" 2>&1 | grep -qxF "[mindstone-sandbox] $1"; }

# The legs that need a reaping server (I1 and I2).
reaping_legs() {
  local row="$1" out dx1 dx2 late s1 s2 r3 c3 g3 to="" ts="" long_call short
  # DX1: a plain `docker exec` (uid 1000, parent 0 in the container) started before the command.
  docker exec -d "${CTR}" sleep "6${TAG}1"
  for _ in $(seq 1 30); do dx1="$(pid_in "sleep 6${TAG}1")" && break; sleep 0.1; done
  # L5: a `docker exec` shell's setsid child; once the shell has exited it is an orphan adopted by PID 1.
  late="$(docker exec "${CTR}" sh -c 'setsid sleep "$1" >/dev/null 2>&1 </dev/null & echo $!' _ "7${TAG}6")"
  check "${row} control: DX1 runs with parent 0, and L5's orphan with parent 1, before the command" '[[ -n "${dx1}" && "$(field_in "${dx1}" 4)" == 0 && -n "${late}" && "$(field_in "${late}" 4)" == 1 ]]'
  local command=""
  IFS= read -r -d '' command <<'CMD' || true
setsid sleep 7@TAG@1 >/dev/null 2>&1 </dev/null &
S1=$!
bash -c 'setsid sleep 7@TAG@2 >/dev/null 2>&1 </dev/null; :' >/dev/null 2>&1 </dev/null &
INNER=$!
setsid bash -c 'bash -c "sleep 7@TAG@5 >/dev/null 2>&1 </dev/null; :"; :' >/dev/null 2>&1 </dev/null &
R3=$!
sleep 0.5
pid_of() { for d in /proc/[0-9]*; do [ "$(tr '\0' ' ' < $d/cmdline 2>/dev/null)" = "$1 " ] && echo ${d#/proc/}; done; }
f() { n=$2; s=$(cat /proc/$1/stat); s=${s##*) }; set -- $s; eval echo \${$n}; }
S2=$(pid_of "sleep 7@TAG@2")
G3=$(pid_of "sleep 7@TAG@5")
C3=$(f $G3 2)
echo "S1 $S1 sid=$(f $S1 4) pgrp=$(f $S1 3)"
echo "S2 $S2 sid=$(f $S2 4) ppid=$(f $S2 2) inner=$INNER"
echo "TREE $R3 $C3 $G3 rsid=$(f $R3 4) cparent=$(f $C3 2) csid=$(f $C3 4) gsid=$(f $G3 4)"
echo COMMAND-DONE
CMD
  command="${command//@TAG@/${TAG}}"
  out="$(call_exec "${command}")"
  echo "${out}" | sed "s/^/  ${row} command: /"
  s1="$(echo "${out}" | awk '$1 == "S1" { print $2 }')"
  s2="$(echo "${out}" | awk '$1 == "S2" { print $2 }')"
  r3="$(echo "${out}" | awk '$1 == "TREE" { print $2 }')"
  c3="$(echo "${out}" | awk '$1 == "TREE" { print $3 }')"
  g3="$(echo "${out}" | awk '$1 == "TREE" { print $4 }')"
  check "${row} control: the command ran to its end" '[[ "${out}" == *COMMAND-DONE* && "${out}" == *"\"exit\":0"* ]]'
  check "${row} control: the L1 stray had a session and group of its own" '[[ -n "${s1}" ]] && echo "${out}" | grep -q "^S1 ${s1} sid=${s1} pgrp=${s1}$"'
  check "${row} control: the L1b stray had its own session and the background job as its parent" '[[ -n "${s2}" ]] && echo "${out}" | grep -Eq "^S2 ${s2} sid=${s2} ppid=([0-9]+) inner=\\1$"'
  check "${row} control: the L1c tree was root, child and grandchild in the root's own session" '[[ -n "${r3}" && -n "${c3}" && -n "${g3}" ]] && echo "${out}" | grep -q "^TREE ${r3} ${c3} ${g3} rsid=${r3} cparent=${r3} csid=${r3} gsid=${r3}$"'
  check "${row} L1 a command's setsid stray is reaped" '[[ -n "${s1}" ]] && gone_in "${s1}" "sleep 7${TAG}1" 3'
  check "${row} L1b a stray whose parent dies in the group kill is reaped" '[[ -n "${s2}" ]] && gone_in "${s2}" "sleep 7${TAG}2" 3'
  check "${row} L1c a three-deep tree is reaped in one finish" '[[ -n "${g3}" ]] && gone_in "${r3}" "bash -c bash -c \"sleep 7${TAG}5 >/dev/null 2>&1 </dev/null; :\"; :" 3 && gone_in "${c3}" "bash -c sleep 7${TAG}5 >/dev/null 2>&1 </dev/null; :" 3 && gone_in "${g3}" "sleep 7${TAG}5" 3'
  check "${row} L5 an orphan started after the server, before the command, is reaped when the command ends" 'gone_in "${late}" "sleep 7${TAG}6" 3'
  sleep 1.2
  check "${row} DX1 a docker exec process started before a command is kept" 'alive_in "${dx1}" "sleep 6${TAG}1"'
  # L6, L6b, DX2: two commands at once, and a docker exec started while the long one runs.
  call_exec "timeout 60 sleep 7${TAG}7 >/dev/null 2>&1 </dev/null & sleep 4; echo LONG-DONE" >"${TMP_DIR}/${row}-long.out" 2>&1 &
  long_call=$!
  for _ in $(seq 1 40); do
    to="$(pid_in "timeout 60 sleep 7${TAG}7")" || to=""
    ts="$(pid_in "sleep 7${TAG}7")" || ts=""
    [[ -n "${to}" && -n "${ts}" ]] && break
    sleep 0.1
  done
  check "${row} control: the long command's timeout is in a group of its own, in the command's session" '[[ -n "${to}" && -n "${ts}" && "$(field_in "${to}" 5)" == "${to}" && "$(field_in "${to}" 6)" == "$(field_in "${to}" 4)" && "$(field_in "${ts}" 5)" == "${to}" ]]'
  docker exec -d "${CTR}" sleep "6${TAG}2"
  for _ in $(seq 1 30); do dx2="$(pid_in "sleep 6${TAG}2")" && break; sleep 0.1; done
  short="$(call_exec "echo SHORT-DONE")"
  check "${row} control: the short command ran to its end" '[[ "${short}" == *SHORT-DONE* && "${short}" == *"\"exit\":0"* ]]'
  sleep 1.2
  check "${row} L6 a running command's timeout (a group of its own, same session) is kept when another command ends" 'alive_in "${to}" "timeout 60 sleep 7${TAG}7" && alive_in "${ts}" "sleep 7${TAG}7"'
  wait "${long_call}" || true
  check "${row} control: the long command ran to its end" 'grep -q LONG-DONE "${TMP_DIR}/${row}-long.out"'
  check "${row} L6b the timeout and its sleep are reaped once their command has ended" 'gone_in "${to}" "timeout 60 sleep 7${TAG}7" 3 && gone_in "${ts}" "sleep 7${TAG}7" 3'
  sleep 1.2
  check "${row} DX2 a docker exec process started during a command is kept" '[[ -n "${dx2}" ]] && alive_in "${dx2}" "sleep 6${TAG}2"'
}

if has_row I1; then
  sandbox i1
  # The command line, not the name: Node 24's main thread names itself MainThread in /proc/PID/comm.
  check "I1 control: PID 1 is the server (/proc/1/cmdline is node /opt/mindstone-sandbox/server.mjs)" '[[ "$(cmdline_of_1)" == "node /opt/mindstone-sandbox/server.mjs " ]]'
  check "I1 control: the log says reaping on (PID 1 of this process namespace)" 'logs_have "reaping on (PID 1 of this process namespace)"'
  reaping_legs I1
  stop_sandbox "${CTR}"
fi
if has_row I2; then
  sandbox i2 --init
  check "I2 control: /proc/1/comm is docker-init" '[[ "$(cx cat /proc/1/comm)" == docker-init ]]'
  check "I2 control: the log says reaping on (a child of docker-init, which is PID 1)" 'logs_have "reaping on (a child of docker-init, which is PID 1)"'
  reaping_legs I2
  stop_sandbox "${CTR}"
fi
if has_row I3; then
  sandbox i3 --init --entrypoint bash -- -c 'node /opt/mindstone-sandbox/server.mjs & wait'
  check "I3 control: /proc/1/comm is docker-init" '[[ "$(cx cat /proc/1/comm)" == docker-init ]]'
  check "I3 the server, a child of bash under docker-init, logs reaping off with a parent other than 1" 'docker logs "${CTR}" 2>&1 | grep -Eq "^\[mindstone-sandbox\] reaping off: not the sandbox container.s process \(pid [0-9]+, parent ([02-9]|[1-9][0-9]+), PID 1 is docker-init\)$"'
  OUT="$(call_exec "setsid sleep 7${TAG}8 >/dev/null 2>&1 </dev/null & echo \"STRAY \$!\"; sleep 0.5; echo I3-DONE")"
  STRAY="$(echo "${OUT}" | awk '$1 == "STRAY" { print $2 }')"
  check "I3 control: the command ran to its end" '[[ "${OUT}" == *I3-DONE* && -n "${STRAY}" ]]'
  sleep 1.2
  check "I3 the command's setsid stray is still running: reaping is off" 'alive_in "${STRAY}" "sleep 7${TAG}8"'
  stop_sandbox "${CTR}"
fi
if has_row I4; then
  # PID 1 is the bash below (several commands, so it doesn't exec the smoke). No port is published: the smoke's server
  # listens inside the container. It runs as this host's uid, so it can read the mounted checkout whatever that uid is.
  I4_MOUNT=()
  I4_ENV=""
  if [[ -n "${MUT_DIR}" ]]; then I4_MOUNT=(-v "${MUT_DIR}:/mut:ro"); I4_ENV="SERVER=/mut/server.mjs SANDBOX_REAPER_HOST_MUTANT_OK=1"; fi
  # The bound: PID 1 here is bash, which ignores a TERM the docker client forwards, so the smoke runs under a timeout
  # inside the container (540 s, then KILL 5 s later), and the client under one outside (600 s, then KILL 15 s later).
  # Cleanup removes the container by its cidfile either way.
  set +e
  timeout -k 15 600 docker run --cidfile "${TMP_DIR}/i4.cid" --name "mindstone-reaper-i4-${RUN_ID}" "${LABELS[@]}" "${LIMITS[@]}" \
    -u "$(id -u):$(id -g)" --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp --tmpfs /workspace:uid=1000,gid=1000,exec -v "${ROOT}:/src:ro" ${I4_MOUNT[@]+"${I4_MOUNT[@]}"} \
    --entrypoint bash "${IMAGE}" -c "cd /src && timeout -k 5 540 env TMPDIR=/tmp MINDSTONE_SMOKE_PORT_BASE=${BASE} SANDBOX_REAPER_PARTS=3 ${I4_ENV} ./scripts/smoke-sandbox-reaper.sh; status=\$?; echo \"I4-EXIT \${status}\"; exit \${status}" \
    >"${TMP_DIR}/i4.log" 2>&1
  I4_STATUS=$?
  set -e
  sed 's/^/  I4: /' "${TMP_DIR}/i4.log"
  check "I4 control: PID 1 in the container is bash, and it adopts orphans" 'grep -q "^an orphan here is adopted by pid 1 (bash)$" "${TMP_DIR}/i4.log"'
  check "I4 the host rows pass in a container whose PID 1 is bash (reaping off, the decoy kept)" '[[ "${I4_STATUS}" == 0 ]] && grep -q "^I4-EXIT 0$" "${TMP_DIR}/i4.log" && grep -q "^ok H1 " "${TMP_DIR}/i4.log" && grep -q "^Sandbox reaper smoke: host legs passed.$" "${TMP_DIR}/i4.log"'
  [[ ! -s "${TMP_DIR}/i4.cid" ]] || remove_ours "$(cat "${TMP_DIR}/i4.cid")"
fi
if has_row H4; then
  if [[ -n "${MUT_DIR}" ]]; then
    echo "SKIP H4: it runs only the unmodified server (SANDBOX_SERVER_DIR is set)"
  elif [[ ! -r /proc/self/stat || "$(uname -s)" != Linux ]]; then
    echo "SKIP H4: it needs a Linux Docker host, where the server and the containers share /proc"
  else
    # H4 runs this checkout's server on the host. First, it must be the committed server (no local edits under
    # sandbox/), and its gate must hold against the made-up /proc root, where stops are recorded and none is sent: part
    # 2 of the reaper smoke, whose F4 fails a server that logs "reaping off" and reaps anyway.
    GATED=(sandbox scripts/smoke-sandbox-reaper.sh scripts/smoke-sandbox-reaper-image.sh)
    if ! git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      echo "FAIL H4 control: not a git checkout, so local changes to the server can't be ruled out; H4 was not started"
      exit 1
    fi
    if [[ -n "$(git -C "${ROOT}" status --porcelain -- "${GATED[@]}")" ]]; then
      echo "FAIL H4 control: the server or its gate has local changes, so H4 was not started: $(git -C "${ROOT}" status --porcelain -- "${GATED[@]}" | tr '\n' ' ')"
      exit 1
    fi
    # Part 2 for exactly the server H4 starts, whatever the caller's environment holds; its F rows must have run.
    F_ROWS=0
    if env -u SANDBOX_REAPER_SYNTHETIC_ONLY -u REAP_MODULE SERVER="${ROOT}/sandbox/server.mjs" MINDSTONE_SMOKE_PORT_BASE="${BASE}" \
         SANDBOX_REAPER_PARTS=2 ./scripts/smoke-sandbox-reaper.sh >"${TMP_DIR}/h4-gate.log" 2>&1; then
      F_ROWS="$(grep -c '^ok F' "${TMP_DIR}/h4-gate.log" || true)"
    fi
    if [[ "${F_ROWS}" -lt 9 ]] || ! grep -q '^ok F4 ' "${TMP_DIR}/h4-gate.log" \
       || ! grep -qx 'Sandbox reaper smoke: made-up /proc root checks passed.' "${TMP_DIR}/h4-gate.log"; then
      echo "FAIL H4 control: part 2 (the made-up root) didn't pass with its 9 F rows for this checkout's server (${F_ROWS} ran), so H4 was not started"
      tail -20 "${TMP_DIR}/h4-gate.log"
      exit 1
    fi
    echo "ok H4 control: part 2 (the made-up root) passes for this checkout's server, ${F_ROWS} F rows ok, F4 among them"
    mkdir -p "${TMP_DIR}/workspace"
    EXEC_CWD="${TMP_DIR}/workspace"
    env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" \
      node sandbox/server.mjs >"${TMP_DIR}/h4.log" 2>&1 &
    H4_SERVER=$!
    HOST_PIDS+=("${H4_SERVER}")
    wait_health "H4 host server"
    if ! grep -q '^\[mindstone-sandbox\] reaping off: ' "${TMP_DIR}/h4.log" || grep -q '^\[mindstone-sandbox\] reaping on' "${TMP_DIR}/h4.log"; then
      echo "FAIL H4 the host server does not log \"reaping off\": stopped before any command was sent"
      cat "${TMP_DIR}/h4.log"
      kill "${H4_SERVER}" >/dev/null 2>&1 || true
      exit 1
    fi
    echo "ok H4 control: the host server logs $(grep '^\[mindstone-sandbox\] reaping off: ' "${TMP_DIR}/h4.log")"
    DECOY_CTR="$(docker run -d --name "mindstone-reaper-h4-decoy-${RUN_ID}" "${LABELS[@]}" "${LIMITS[@]}" -u "$(id -u):$(id -g)" \
      --entrypoint sleep "${IMAGE}" 600)" \
      || { remove_ours "mindstone-reaper-h4-decoy-${RUN_ID}"; echo "FAIL H4 control: the decoy container didn't start"; exit 1; }
    CONTAINERS+=("${DECOY_CTR}")
    DECOY_PID="$(docker inspect -f '{{.State.Pid}}' "${DECOY_CTR}")"
    check "H4 control: the decoy container runs as this uid ($(id -u)), started after the server" '[[ "${DECOY_PID}" -gt 0 ]] && [[ "$(awk "/^Uid:/ { print \$2 }" "/proc/${DECOY_PID}/status")" == "$(id -u)" ]]'
    OUT="$(call_exec "setsid sleep 7${TAG}9 >/dev/null 2>&1 </dev/null & echo \"STRAY \$!\"; sleep 0.5; echo H4-DONE")"
    H4_STRAY="$(echo "${OUT}" | awk '$1 == "STRAY" { print $2 }')"
    [[ -z "${H4_STRAY}" ]] || HOST_PIDS+=("${H4_STRAY}") # left running on a host; cleanup stops it by this pid
    check "H4 control: the command ran to its end" '[[ "${OUT}" == *H4-DONE* && "${OUT}" == *"\"exit\":0"* ]]'
    sleep 1.5
    check "H4 a same-uid container started after the host server is still running after a command ends (no exit 137)" '[[ "$(docker inspect -f "{{.State.Running}} {{.State.ExitCode}}" "${DECOY_CTR}")" == "true 0" ]]'
    kill "${H4_SERVER}" >/dev/null 2>&1 || true
    port_free || true
  fi
fi

if [[ "${FAILED}" -ne 0 ]]; then echo "${FAILED} image check(s) failed"; exit 1; fi
completed=1
echo "Sandbox reaper image smoke: the rows run (${ROWS}) passed."
