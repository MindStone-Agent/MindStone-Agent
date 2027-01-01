#!/usr/bin/env bash
# Mutation check for the engine guard (#396): each rule in sandbox/control/guard.mjs is broken in a copy of the tree,
# and scripts/smoke-sandbox-guard.sh must fail on the row named for that mutant (its text in the smoke's output; a
# failure on some other row is not a kill). Nothing is built: the guard is plain JavaScript. The working tree is never
# changed. One mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-sandbox-guard-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Engine guard mutation check =="

copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts"
  rsync -a sandbox/ "${WORK}/tree/sandbox/"
  cp scripts/smoke-sandbox-guard.sh scripts/smoke-sandbox-guard.mjs scripts/stub-docker-engine.mjs "${WORK}/tree/scripts/"
}
# 0 when the smoke passes, by its own pass line as well as its exit code.
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-sandbox-guard.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "Engine guard smoke test passed." "${WORK}/smoke.log"
}

if ! anchors_only; then
  copy_tree
  run_smoke || { echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; }
  echo "unmutated copy: the smoke passes"
fi

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break,
# {PIPE} is a "|", and {AND} separates several edits of the file, each found exactly once) | replacement (the same
# number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
R3 an unknown call reaches the dispatch|FAIL GU1 an unknown call is refused|sandbox/control/guard.mjs|      if (!valid.valid) return { ok: false, error: "invalid_call", detail: "the call isn't in the guard's schema" };|      if (false) return { ok: false, error: "invalid_call", detail: "the call isn't in the guard's schema" };
the size cap on a call is gone|FAIL GU1 a body over 16 KB is refused (413)|sandbox/control/guard.mjs|      if (size > GUARD_CALL_MAX_BYTES) {|      if (false) {
R4 (a) the body needn't equal the template|FAIL GU15 every one of|sandbox/control/guard.mjs|  if (!deepEqual(body, template)) refuse("R4 (a)"|  if (false) refuse("R4 (a)"
R4 (b) the invariants aren't checked|FAIL GU15 a template with Env gains NODE_OPTIONS is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(body, template)) refuse("R4 (a)", "the body isn't the template's");\n  assertSandboxInvariants(body, ctx);|  if (!deepEqual(body, template)) refuse("R4 (a)", "the body isn't the template's");
R4 Env names come from the template|FAIL GU15 a template with Env gains NODE_OPTIONS is refused by the invariants|sandbox/control/guard.mjs|  if (names.length !== allowed.length {PIPE}{PIPE} !allowed.every|  if (false && !allowed.every
R4 User root passes|FAIL GU15 a template with User root is refused by the invariants|sandbox/control/guard.mjs|  if (body.User !== wantUser {PIPE}{PIPE} !/^[1-9][0-9]*:[1-9][0-9]*$/.test(String(body.User))) refuse|  if (false) refuse
R4 Privileged passes|FAIL GU15 a template with Privileged is refused by the invariants|sandbox/control/guard.mjs|  if (host.Privileged !== false) refuse|  if (false) refuse
R4 CapAdd isn't forbidden|FAIL GU15 a template with CapAdd is refused by the invariants|sandbox/control/guard.mjs|"GroupAdd", "CapAdd", "Devices",|"GroupAdd", "Devices",
R4 the mounts aren't checked|FAIL GU15 a template with the project bind on a configured agent that isn't the project agent is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(host.Mounts, wantMounts)) refuse|  if (false) refuse
R4 a limit over the ceiling passes the spec check|FAIL GU17 memory above the ceiling is refused by the guard (over_ceiling)|sandbox/control/guard.mjs|    if (limits[name] > ceiling) throw|    if (false) throw
R29 the project folder for any ca- or ua- id|FAIL GU9 project for a ua- id is refused|sandbox/control/guard.mjs|  if (spec.project === true && (config.projectDir === "" {PIPE}{PIPE} id !== config.projectAgentSandboxId)) {|  if (spec.project === true && config.projectDir === "") {
the memory rule isn't checked|FAIL GU17 a workspace that breaks the memory rule is refused by the guard (limits_inconsistent)|sandbox/control/guard.mjs|  if (tmpfsMb + EXEC_SERVER_MB > limits.memoryMb) {|  if (false) {
R4b Internal false passes the invariants|FAIL GU18 a template with Internal false is refused by the invariants|sandbox/control/guard.mjs|  if (body.Internal !== true) refuse|  if (false) refuse
R4b (a) the network body needn't equal the template|FAIL GU18 every one of|sandbox/control/guard.mjs|  if (!deepEqual(body, template)) refuse("R4b (a)"|  if (false) refuse("R4b (a)"
R4c the schema isn't checked in the sink|FAIL GU19 attach is refused with zero bytes written|sandbox/control/guard.mjs|    if (!valid.valid) throw new GuardError("invalid_call", `R4c:|    if (false) throw new GuardError("invalid_call", `R4c:
R4c a filter for another install passes|FAIL GU19 a filter for another install is refused with zero bytes written|sandbox/control/guard.mjs|    if (filters !== undefined && !filters.includes(`=${config.installId}"`)) throw|    if (false) throw
R4c any engine id passes|FAIL GU19 an engine id the guard didn't create or list is refused with zero bytes written|sandbox/control/guard.mjs|    if (engineId && !known.has(engineId[2])) throw|    if (false) throw
R4c any image passes|FAIL GU19 another image is refused with zero bytes written|sandbox/control/guard.mjs|    if (image && image[1] !== config.image) throw|    if (false) throw
R4c a body other than the checked one passes|FAIL GU19 a network create whose body isn't the checked one is refused with zero bytes written|sandbox/control/guard.mjs|    if (checked.body !== undefined && checked.body.Container === undefined && !deepEqual(checked.body, expectBody)) {|    if (false) {
R5 a second gateway is accepted|FAIL GU11 two gateways: stack_not_running, nothing connected|sandbox/control/guard.mjs|    if (matches.length !== 1) throw new GuardError("stack_not_running"|    if (matches.length < 1) throw new GuardError("stack_not_running"
R5 no gateway is accepted|FAIL GU11 no gateway: stack_not_running, nothing connected|sandbox/control/guard.mjs|    if (matches.length !== 1) throw new GuardError("stack_not_running"|    if (matches.length > 1) throw new GuardError("stack_not_running"
R5 the gateway's id is kept between calls|FAIL GU11 a recreated gateway is connected by its new id|sandbox/control/guard.mjs|  async function stackMember(role) {{AND}    known.add(matches[0].Id);\n    return matches[0].Id;|  const stackCache = {};\n  async function stackMember(role) {\n    if (stackCache[role]) return stackCache[role];{AND}    known.add(matches[0].Id);\n    return (stackCache[role] = matches[0].Id);
R5 egress gets no alias|FAIL GU11 egress gets the alias egress and the gateway none|sandbox/control/guard.mjs|[egress, { Aliases: ["egress"] }]|[egress, undefined]
R6 an engine that can't be used still serves|FAIL GU12 an engine that can't serve API 1.47: every call answers engine_unsupported|sandbox/control/guard.mjs|      if (call.call !== "state" && !state.serving) return|      if (false) return
R6 the version floor isn't checked|FAIL GU17 an engine older than the CVE-2024-29018 fix: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (!versionOk(version?.Version)) return|  if (false) return
R6 swap accounting isn't required|FAIL GU17 an engine without swap accounting: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (info?.SwapLimit !== true) return|  if (false) return
R6 any seccomp profile is accepted|FAIL GU17 an engine with seccomp unconfined: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (profile !== "builtin" && profile !== "default") return|  if (false) return
R6 create warnings are ignored|FAIL GU13 a create with a warning fails limits_not_enforced|sandbox/control/guard.mjs|      if (!Array.isArray(warnings) {PIPE}{PIPE} warnings.length > 0) {|      if (false) {
R7 start skips the inspect|FAIL GU14 start checks the labels by inspect first|sandbox/control/guard.mjs|      await inspectOwned("container", container.engineId, id);\n      const response = await engineCall({ method: "POST", path: `${API}/containers/${container.engineId}/start` });|      const response = await engineCall({ method: "POST", path: `${API}/containers/${container.engineId}/start` });
R7 the inspect ignores the sandbox id|FAIL GU14 start refuses a container labeled for another sandbox id|sandbox/control/guard.mjs|(id === undefined {PIPE}{PIPE} labels?.["com.mindstone.sandbox.id"] === id)|true
removeOrphan takes a name it didn't list|FAIL GU14 removeOrphan of a name the guard didn't list is refused|sandbox/control/guard.mjs|      if (!listed[kind].has(name)) throw|      if (false) throw
remove deletes the network before disconnecting|FAIL GU16 remove's engine calls are stop, disconnect, disconnect, container delete, network delete|sandbox/control/guard.mjs|      if (network && inspected) await disconnectStack(network.engineId, Object.keys(inspected.Containers ?? {}));\n|
the caseless spellings aren't bound|FAIL GU10 eight read-only .git spellings|sandbox/control/guard.mjs|  const spellings = config.projectCaseless ? GIT_SPELLINGS : [".git"];|  const spellings = [".git"];
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  if ! anchors_only; then copy_tree; fi
  target="${WORK}/tree/${file}"
  if anchors_only; then mkdir -p "$(dirname "${target}")"; cp "${PROJECT_ROOT}/${file}" "${target}"; fi
  if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish sandbox-guard "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Engine guard mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Engine guard mutation check passed: all ${killed} mutants killed by name."
