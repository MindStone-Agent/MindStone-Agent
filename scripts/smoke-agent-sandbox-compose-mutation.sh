#!/usr/bin/env bash
# Mutation check for the per-agent stack overlay (#396, S5a): each rule in deploy/docker/compose.agent-sandboxes.yml, the
# images' volume roots, the gateway entrypoint's manager token and (S5b) the G11 rules module's CLI (G1, G7, G9 and the
# G9A allowlist) is broken in a copy of the tree, and
# scripts/smoke-agent-sandbox-compose.sh must fail on the row named for that mutant (its FAIL text anywhere in the
# smoke's output; a failure of some other row only is not a kill). Nothing is built: the smoke reads the files with
# `docker compose config` and node. The working tree is never changed. One mutant at a time. No ports.
#
# Before anything runs, every mutant's anchors are checked: each text to find occurs exactly once in its file (in order,
# each edit seeing the ones before it). The unmutated copy must pass the smoke first.
# MUTANT_FILTER=<regex>: only the mutants whose names match. MUTATION_EXPECT=<n> (default: every mutant run) fails a run
# that kills fewer; a run of none, or one that kills none, fails.
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): runs no smoke; only the anchor check.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-sandbox-compose-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent sandbox compose mutation check =="

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break,
# {PIPE} is a "|", and {AND} separates several edits of the file, each found exactly once in the text as the edits before
# it left it) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
guard-socket on the gateway|FAIL G1 only sandbox-guard and sandbox-manager mount the guard-socket volume|deploy/docker/compose.agent-sandboxes.yml|      - manager-token:/run/mindstone-manager\n|      - manager-token:/run/mindstone-manager\n      - guard-socket:/run/mindstone-guard\n
the manager's guard-socket mount without read_only|FAIL G4 the manager's guard-socket mount is read-only|deploy/docker/compose.agent-sandboxes.yml|        target: /run/mindstone-guard\n        read_only: true\n|        target: /run/mindstone-guard\n
the manager's guard-socket mount without nocopy|FAIL G4 the manager's guard-socket mount has nocopy|deploy/docker/compose.agent-sandboxes.yml|        target: /run/mindstone-guard\n        read_only: true\n        volume:\n          nocopy: true\n|        target: /run/mindstone-guard\n        read_only: true\n
the guard as root|FAIL G7 the guard's user is exactly 65534:65534|deploy/docker/compose.agent-sandboxes.yml|    user: "65534:65534"|    user: "0:0"
the guard on a network|FAIL G7 the guard has network_mode none and no network|deploy/docker/compose.agent-sandboxes.yml|    network_mode: none\n|    networks: [app]\n
an extra group on the guard|FAIL G7 the guard's groups are exactly the docker socket's gid and the guard socket's gid|deploy/docker/compose.agent-sandboxes.yml|      - "${MINDSTONE_GUARD_SOCKET_GID:?run install-stack.sh --agent-sandboxes}"\n    network_mode: none|      - "${MINDSTONE_GUARD_SOCKET_GID:?run install-stack.sh --agent-sandboxes}"\n      - "1000"\n    network_mode: none
the Docker socket on the manager|FAIL G8 the manager mounts no Docker socket|deploy/docker/compose.agent-sandboxes.yml|      - egress-networks:/run/mindstone-egress-map\n|      - egress-networks:/run/mindstone-egress-map\n      - /var/run/docker.sock:/var/run/docker.sock\n
the manager without group 1000|FAIL G8 the manager's groups are exactly the guard socket's gid and 1000|deploy/docker/compose.agent-sandboxes.yml|      - "1000"\n|
the manager on app|FAIL G8 the manager is on sandbox-control only|deploy/docker/compose.agent-sandboxes.yml|    networks: [sandbox-control]\n|    networks: [sandbox-control, app]\n
labels on the guard-socket volume|FAIL G12 the guard-socket volume has no labels|deploy/docker/compose.agent-sandboxes.yml|  guard-socket:\n  manager-token:\n|  guard-socket:\n    labels:\n      com.mindstone.install: fixture\n  manager-token:\n
the guard's entrypoint without --disallow-code-generation-from-strings|FAIL G13 the guard's entrypoint is exactly node --disallow-code-generation-from-strings /app/control/guard.mjs|deploy/docker/compose.agent-sandboxes.yml|    entrypoint: ["node", "--disallow-code-generation-from-strings", "/app/control/guard.mjs"]|    entrypoint: ["node", "/app/control/guard.mjs"]
no R5 label on egress|FAIL R5 egress carries com.mindstone.stack=<install id> and com.mindstone.stack.role=egress|deploy/docker/compose.agent-sandboxes.yml|      com.mindstone.stack.role: egress\n|
the shared sandbox without its profile|FAIL PROFILE the shared sandbox is under the shared-sandbox profile|deploy/docker/compose.agent-sandboxes.yml|    profiles: [shared-sandbox]\n|    init: true\n
sandbox-control not internal|FAIL NET sandbox-control is internal|deploy/docker/compose.agent-sandboxes.yml|  sandbox-control:\n    internal: true\n|  sandbox-control:\n    internal: false\n
no depends_on|FAIL ORDER the manager starts after sandbox-guard and gateway|deploy/docker/compose.agent-sandboxes.yml|    depends_on:\n      sandbox-guard:\n        condition: service_started\n      gateway:\n        condition: service_started\n|
the guard-socket folder 0755|FAIL IMG the control image makes /run/mindstone-guard as 65534 with mode 0711|sandbox/control/Dockerfile.manager|-m 0711 /run/mindstone-guard|-m 0755 /run/mindstone-guard
the entrypoint's token 0644|FAIL ENTRY the entrypoint writes the manager's token 0640 in a 0750 folder, group the gateway's gid|scripts/docker-gateway-entrypoint.sh|[managerTokenFile, 0o640]]{AND}0o640);\n      console.log("[docker-gateway-entrypoint] generated the sandbox manager's token.");|[managerTokenFile, 0o644]]{AND}0o644);\n      console.log("[docker-gateway-entrypoint] generated the sandbox manager's token.");
the guard's guard-socket mount read-only|FAIL G4 the guard's guard-socket mount is read-write at /run/mindstone-guard and copies the image's folder|deploy/docker/compose.agent-sandboxes.yml|      - guard-socket:/run/mindstone-guard\n|      - guard-socket:/run/mindstone-guard:ro\n
the guard's root writable|FAIL G7 the guard's root is read-only, with no capabilities and no new privileges|deploy/docker/compose.agent-sandboxes.yml|    network_mode: none\n    read_only: true\n|    network_mode: none\n
NODE_OPTIONS in the guard's environment|FAIL G7 the guard's environment has no NODE_OPTIONS or NODE_UNIQUE_ID, and it reads no env file|deploy/docker/compose.agent-sandboxes.yml|      MINDSTONE_COMPOSE_PROJECT: ${COMPOSE_PROJECT_NAME:-mindstone-stack}\n|      MINDSTONE_COMPOSE_PROJECT: ${COMPOSE_PROJECT_NAME:-mindstone-stack}\n      NODE_OPTIONS: --require=/tmp/preload.js\n
the guard mounts egress-networks|FAIL G7 the guard's mounts are exactly bind:/var/run/docker.sock and volume:/run/mindstone-guard|deploy/docker/compose.agent-sandboxes.yml|      - guard-socket:/run/mindstone-guard\n|      - guard-socket:/run/mindstone-guard\n      - egress-networks:/app/control:ro\n
the guard's socket bind creates its host path|FAIL G7 the guard's mounts are exactly bind:/var/run/docker.sock and volume:/run/mindstone-guard|deploy/docker/compose.agent-sandboxes.yml|        target: /var/run/docker.sock\n        bind:\n          create_host_path: false\n|        target: /var/run/docker.sock\n
the gateway binds /var/run|FAIL G7 the Docker socket is mounted only in sandbox-guard|deploy/docker/compose.agent-sandboxes.yml|      - manager-token:/run/mindstone-manager\n|      - manager-token:/run/mindstone-manager\n      - /var/run:/host-run:ro\n
the guard's memory raised|FAIL G7 the guard's limits are exactly pids 64, memory 128m and 0.5 CPUs|deploy/docker/compose.agent-sandboxes.yml|    mem_limit: 128m\n|    mem_limit: 512m\n
the manager as root|FAIL G8 the manager's user is exactly 10402:10402|deploy/docker/compose.agent-sandboxes.yml|    user: "10402:10402"|    user: "0:0"
the manager's root writable|FAIL G8 the manager's root is read-only, with no capabilities and no new privileges|deploy/docker/compose.agent-sandboxes.yml|      - "1000"\n    read_only: true\n|      - "1000"\n
an extra mount on the manager|FAIL G8 the manager's mounts are exactly the guard-socket, manager-token and egress-networks volumes|deploy/docker/compose.agent-sandboxes.yml|      - egress-networks:/run/mindstone-egress-map\n|      - egress-networks:/run/mindstone-egress-map\n      - skill-files:/skills:ro\n
the manager's token mount read-write|FAIL G8 the manager mounts manager-token read-only|deploy/docker/compose.agent-sandboxes.yml|        source: manager-token\n        target: /run/mindstone-manager\n        read_only: true\n|        source: manager-token\n        target: /run/mindstone-manager\n
the manager without a pids limit|FAIL G8 the manager's limits are exactly pids 64, memory 256m and 0.5 CPUs|deploy/docker/compose.agent-sandboxes.yml|    pids_limit: 64\n    mem_limit: 256m\n|    mem_limit: 256m\n
a command on the manager|FAIL G8 the manager runs the control image's entrypoint, node --disallow-code-generation-from-strings /app/control/manager.mjs, with no compose entrypoint or command|deploy/docker/compose.agent-sandboxes.yml|    pull_policy: never\n|    pull_policy: never\n    command: ["--inspect=0.0.0.0:9229"]\n
NODE_OPTIONS in the manager's environment|FAIL G8 the manager's environment has no NODE_OPTIONS or NODE_UNIQUE_ID, and it reads no env file|deploy/docker/compose.agent-sandboxes.yml|      MINDSTONE_MANAGER_HOST: 0.0.0.0\n|      MINDSTONE_MANAGER_HOST: 0.0.0.0\n      NODE_OPTIONS: --inspect\n
egress on sandbox-control|FAIL NET only the gateway and the manager are on sandbox-control|deploy/docker/compose.agent-sandboxes.yml|    networks: [outbound]\n|    networks: [outbound, sandbox-control]\n
a wrong manager URL|FAIL GWENV the gateway's MINDSTONE_SANDBOX_MANAGER_URL and MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE reach the manager and its token|deploy/docker/compose.agent-sandboxes.yml|      MINDSTONE_SANDBOX_MANAGER_URL: http://sandbox-manager:8091|      MINDSTONE_SANDBOX_MANAGER_URL: http://sandbox-manager:8092
a default for a required variable|FAIL REQ config without MINDSTONE_SANDBOX_IMAGE fails with "run install-stack.sh --agent-sandboxes"|deploy/docker/compose.agent-sandboxes.yml|      MINDSTONE_SANDBOX_IMAGE: ${MINDSTONE_SANDBOX_IMAGE:?run install-stack.sh --agent-sandboxes}|      MINDSTONE_SANDBOX_IMAGE: ${MINDSTONE_SANDBOX_IMAGE:-mindstone-stack-sandbox:latest}
the guard's install id under another name|FAIL LOAD the guard's and the manager's own config loaders read the resolved environments with no problems|deploy/docker/compose.agent-sandboxes.yml|      MINDSTONE_INSTALL_ID: ${MINDSTONE_INSTALL_ID:?run install-stack.sh --agent-sandboxes}|      MINDSTONE_STACK_INSTALL_ID: ${MINDSTONE_INSTALL_ID:?run install-stack.sh --agent-sandboxes}
G11 prints G11_OK after a refusal|FAIL G11 the rules module's CLI refuses the G9H fixture, naming each problem's service, and exits 1|scripts/agent-sandbox-compose-rules.mjs|  if (problems.length > 0) process.exit(1);\n|
G11 leaves G9 out|FAIL G11 the rules module's CLI refuses the G9H fixture, naming each problem's service, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    ...checkG9(full).map((p) => `G9, nothing else reaches the engine, the host or the guard's and the manager's namespaces: ${p}`),\n|
G11 leaves G9A out|FAIL G11 the rules module's CLI refuses the G9H fixture, naming each problem's service, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    ...checkG9A(full, base).map((p) => `G9A, ${p}`),\n|
G11 leaves G1 out|FAIL G11 the rules module's CLI refuses an override that gives the gateway guard-socket, naming the gateway, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    ...checkG1(full).map((p) => `G1, only sandbox-guard and sandbox-manager mount the guard-socket volume: it is ${p}`),\n|
G11 takes a stack without the guard and the manager|FAIL G11 the rules module's CLI refuses compose.yml alone, saying there is no sandbox-guard and no sandbox-manager service, and exits 1|scripts/agent-sandbox-compose-rules.mjs|  const missing = [GUARD, MANAGER].filter(|  const missing = [].filter(
G11 unreadable stdin exits 0|FAIL G11 the rules module's CLI answers G11_UNREADABLE and exits 2 on stdin that isn't JSON|scripts/agent-sandbox-compose-rules.mjs|    console.log("G11_UNREADABLE the input on stdin isn't JSON");\n    process.exit(2);|    console.log("G11_UNREADABLE the input on stdin isn't JSON");\n    process.exit(0);
G11 echoes the input that isn't JSON|FAIL G11 the rules module's CLI answers G11_UNREADABLE and exits 2 on stdin that isn't JSON|scripts/agent-sandbox-compose-rules.mjs|    console.log("G11_UNREADABLE the input on stdin isn't JSON");|    console.log("G11_UNREADABLE the input on stdin isn't JSON (" + Buffer.concat(chunks).toString("utf8") + ")");
G11 takes JSON with no project name|FAIL G11 the rules module's CLI answers G11_UNREADABLE and exits 2 on JSON that isn't a compose config (no name)|scripts/agent-sandbox-compose-rules.mjs| && typeof x.name === "string";|;
G9A leaves binds out|FAIL G9A G11 refuses an override that binds /proc/1/root (the host's root) into the console, by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    if (m?.type === "bind" && typeof m.source === "string") out.push(|    if (false) out.push(
G9A leaves secrets out|FAIL G9A G11 refuses an override's top-level secret with file: /var/run/docker.sock that the console gets, by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|export const FILE_KINDS = ["secrets", "configs"];|export const FILE_KINDS = ["configs"];
G9A leaves configs out|FAIL G9A G11 refuses an override's top-level config with file: /var/run/docker.sock that the console gets, by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|export const FILE_KINDS = ["secrets", "configs"];|export const FILE_KINDS = ["secrets"];
G9A leaves top-level bind volumes out|FAIL G9A G11 refuses an override's top-level volume bound to /etc (driver_opts o: bind) that the console mounts, by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    if (typeof device === "string" && canon(v) !== canon(base.volumes?.[key])) bad.push(|    if (false) bad.push(
G9A leaves build contexts out|FAIL G9A G11 refuses an override's build context /etc (the console), additional context / (the gateway) and Dockerfile outside its context (egress), by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|      if (fb.context !== bb?.context) bad.push(|      if (false) bad.push(
G9A leaves additional contexts out|FAIL G9A G11 refuses an override's build context /etc (the console), additional context / (the gateway) and Dockerfile outside its context (egress), by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|      if (canon(fb.additional_contexts ?? {}) !== canon(bb?.additional_contexts ?? {})) bad.push(|      if (false) bad.push(
G9A leaves a Dockerfile outside its context out|FAIL G9A G11 refuses an override's build context /etc (the console), additional context / (the gateway) and Dockerfile outside its context (egress), by G9A, and exits 1|scripts/agent-sandbox-compose-rules.mjs|      if (dockerfileOutside(fb) && (|      if (false && (
G9A ignores the base|FAIL G11 the rules module's CLI prints G11_OK and exits 0 with a harmless compose.override.yml (an environment variable and a label) and the project overlays, in dc()'s order, against the stack without it|scripts/agent-sandbox-compose-rules.mjs|    const have = new Set(hostPathsOf(base, b).map(hostKey));|    const have = new Set();
device_cgroup_rules allowed|FAIL G9 G11 refuses an override that gives the console device_cgroup_rules, by G9, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    if (name !== GUARD && s.device_cgroup_rules?.length) bad.push(|    if (false) bad.push(
unconfined not matched|FAIL G9 G11 refuses an override that gives the console security_opt seccomp=unconfined, by G9, and exits 1|scripts/agent-sandbox-compose-rules.mjs|o.includes("unconfined") {PIPE}{PIPE} o.includes("systempaths")|o.includes("systempaths")
security_opt not checked|FAIL G9 G11 refuses an override that gives the console security_opt systempaths=unconfined, by G9, and exits 1|scripts/agent-sandbox-compose-rules.mjs|    if (opts.length) bad.push(|    if (false) bad.push(
EOT

# apply FILE FIND REPLACE: every edit of the mutant, in order; exit 3 when a text to find isn't there exactly once.
apply() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    print(f"{len(finds)} texts to find and {len(replaces)} replacements")
    sys.exit(3)
try:
    text = open(path).read()
except OSError as error:
    print(f"no file {path}: {error}")
    sys.exit(3)
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if not find:
        print("a text to find is empty")
        sys.exit(3)
    if text.count(find) != 1:
        print(f"found {text.count(find)} times, wanted exactly 1: {find.splitlines()[0][:100]!r}")
        sys.exit(3)
    text = text.replace(find, replace, 1)
open(path, "w").write(text)
PY
}

# Every anchor, checked first, against a scratch copy of the file as it is in the working tree (never the tree itself).
stale=0
total=0
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  total=$((total + 1))
  scratch="${WORK}/anchors/$(printf '%s' "${file}" | tr '/' '_')"
  mkdir -p "${WORK}/anchors"
  rm -f "${scratch}"
  cp "${PROJECT_ROOT}/${file}" "${scratch}" 2>/dev/null || true
  rc=0
  why="$(apply "${scratch}" "${find}" "${replace}" 2>&1)" || rc=$?
  if [[ ${rc} -eq 0 && -n "${expect}" ]]; then
    if anchors_only; then anchors_ok; fi
  else
    [[ -n "${expect}" ]] || why="no row named"
    stale=$((stale + 1))
    if anchors_only; then anchors_stale "${name}" "${why}"; else echo "STALE ANCHOR: ${name}: ${why}"; fi
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish agent-sandbox-compose "exactly once"; fi
if [[ ${total} -eq 0 ]]; then echo "Agent sandbox compose mutation check failed: no mutant is listed."; exit 1; fi
if [[ ${stale} -gt 0 ]]; then echo "Agent sandbox compose mutation check failed: ${stale} of ${total} mutants have a stale anchor (nothing was run)."; exit 1; fi
echo "anchors: all ${total} mutants match exactly once"
# Full mode runs only inside a test lane on the test host, which sets MINDSTONE_TEST_LANE. Anchors-only mode (above)
# runs anywhere.
if [[ -z "${MINDSTONE_TEST_LANE:-}" ]]; then
  echo "Agent sandbox compose mutation check refused: full mode runs only inside a test lane on the test host (which sets MINDSTONE_TEST_LANE). Elsewhere, run it with MUTATION_ANCHORS_ONLY=1."
  exit 2
fi

# The copy: only what the smoke reads.
copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts" "${WORK}/tree/deploy/docker" "${WORK}/tree/sandbox/control" "${WORK}/tree/sandbox/egress"
  cp deploy/docker/*.yml "${WORK}/tree/deploy/docker/"
  cp Dockerfile "${WORK}/tree/Dockerfile"
  # The control image's Dockerfile, and the guard's and the manager's code for LOAD (it imports their config loaders,
  # which read the contract's schemas).
  cp sandbox/control/Dockerfile.manager sandbox/control/*.mjs sandbox/control/*.json "${WORK}/tree/sandbox/control/"
  cp sandbox/egress/Dockerfile "${WORK}/tree/sandbox/egress/"
  # The rules module (S5b): the smoke imports its rules and runs its CLI (the installer's G11 check).
  cp scripts/docker-gateway-entrypoint.sh scripts/smoke-agent-sandbox-compose.sh scripts/smoke-agent-sandbox-compose.mjs scripts/agent-sandbox-compose-rules.mjs "${WORK}/tree/scripts/"
}
smoke_rc=0
# 0 when the smoke passes, by its own pass line as well as its exit code. smoke_rc 2: skipped (no Docker Compose v2).
run_smoke() {
  smoke_rc=0
  (cd "${WORK}/tree" && ./scripts/smoke-agent-sandbox-compose.sh </dev/null >"${WORK}/smoke.log" 2>&1) || smoke_rc=$?
  [[ ${smoke_rc} -eq 0 ]] && grep -qF "Agent sandbox compose smoke test passed." "${WORK}/smoke.log"
}

copy_tree
if ! run_smoke; then
  if [[ ${smoke_rc} -eq 2 ]]; then echo "Agent sandbox compose mutation check can't run here: $(head -3 "${WORK}/smoke.log" | tr '\n' ' ')"; exit 2; fi
  echo "the unmutated copy fails the smoke (exit ${smoke_rc}):"; grep -E '^FAIL' "${WORK}/smoke.log" | head -20; tail -5 "${WORK}/smoke.log"; exit 1
fi
echo "unmutated copy: the smoke passes"

killed=0
ran=0
filtered=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  if [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then filtered=$((filtered + 1)); continue; fi
  ran=$((ran + 1))
  copy_tree
  if ! why="$(apply "${WORK}/tree/${file}" "${find}" "${replace}" 2>&1)"; then broken+=("${name} (${why})"); continue; fi
  if cmp -s "${PROJECT_ROOT}/${file}" "${WORK}/tree/${file}"; then broken+=("${name} (the edit changed nothing)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF -- "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${expect}]"
  else
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "NOT KILLED BY NAME: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160); exit ${smoke_rc})"
  fi
done <<<"${MUTANTS}"

not_run_text="$((total - ran)) of ${total} listed mutants not run (${filtered} left out by MUTANT_FILTER)"
# A run of no mutants, or one that killed none, proves nothing.
if [[ ${ran} -eq 0 ]]; then echo "Agent sandbox compose mutation check failed: no mutant ran (check MUTANT_FILTER)."; exit 1; fi
if [[ ${killed} -eq 0 ]]; then echo "Agent sandbox compose mutation check failed: no mutant was killed."; exit 1; fi
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'NOT KILLED BY NAME: %s\n' "${wrong[@]}"; fi
expect_kills="${MUTATION_EXPECT:-${ran}}"
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 || ${killed} -lt ${expect_kills} ]]; then
  echo "Agent sandbox compose mutation check failed: ${killed} of ${ran} killed by name (${expect_kills} expected), ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} not killed by name; ${not_run_text}."
  exit 1
fi
echo "Agent sandbox compose mutation check passed: all ${killed} mutants run were killed by the row named for them; ${not_run_text}."
