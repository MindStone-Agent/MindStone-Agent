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
  mkdir -p "${WORK}/tree/deploy"
  rsync -a deploy/docker/ "${WORK}/tree/deploy/docker/"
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
R4c any engine id passes|FAIL GU19 an engine id the guard didn't create or list is refused with zero bytes written|sandbox/control/guard.mjs|    if (engineId && !(known.sandbox.has(engineId[2]) {PIPE}{PIPE} (inspectsContainer && known.stack.has(engineId[2])))) {|    if (false) {
R4c any image passes|FAIL GU19 another image is refused with zero bytes written|sandbox/control/guard.mjs|    if (image && image[1] !== config.image) throw|    if (false) throw
R4c a body other than the checked one passes|FAIL GU19 a network create whose body isn't the checked one is refused with zero bytes written|sandbox/control/guard.mjs|    if (checked.body !== undefined && checked.body.Container === undefined && !deepEqual(checked.body, expectBody)) {|    if (false) {
R5 a second gateway is accepted|FAIL GU11 two gateways: stack_not_running, nothing connected|sandbox/control/guard.mjs|    if (matches.length !== 1) throw new GuardError("stack_not_running"|    if (matches.length < 1) throw new GuardError("stack_not_running"
R5 no gateway is accepted|FAIL GU11 no gateway: stack_not_running, nothing connected|sandbox/control/guard.mjs|    if (matches.length !== 1) throw new GuardError("stack_not_running"|    if (matches.length > 1) throw new GuardError("stack_not_running"
R5 a compose one-off counts as the gateway|FAIL GU11 a running one-off gateway beside the service one: connect attaches exactly the service gateway and egress|sandbox/control/guard.mjs| && c.Labels?.["com.docker.compose.oneoff"] === "False");|);
R5 the gateway's id is kept between calls|FAIL GU11 a recreated gateway is connected by its new id|sandbox/control/guard.mjs|  async function stackMember(role) {{AND}    known.stack.add(matches[0].Id);\n    return matches[0].Id;|  const stackCache = {};\n  async function stackMember(role) {\n    if (stackCache[role]) return stackCache[role];{AND}    known.stack.add(matches[0].Id);\n    return (stackCache[role] = matches[0].Id);
R5 egress gets no alias|FAIL GU11 egress gets the alias egress and the gateway none|sandbox/control/guard.mjs|[egress, { Aliases: ["egress"] }, "egress"]|[egress, undefined, "egress"]
R6 an engine that can't be used still serves|FAIL GU12 an engine that can't serve API 1.47: every call answers engine_unsupported|sandbox/control/guard.mjs|      if (call.call !== "state" && !state.serving) return|      if (false) return
R6 the version floor isn't checked|FAIL GU17 an engine older than the CVE-2024-29018 fix: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (!versionOk(version?.Version)) return|  if (false) return
R6 swap accounting isn't required|FAIL GU17 an engine without swap accounting: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (info?.SwapLimit !== true) return|  if (false) return
R6 any seccomp profile is accepted|FAIL GU17 an engine with seccomp unconfined: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (profile !== "builtin" && profile !== "default") return|  if (false) return
R6 create warnings are ignored|FAIL GU13 a create with a warning fails limits_not_enforced|sandbox/control/guard.mjs|      if (!Array.isArray(warnings) {PIPE}{PIPE} warnings.length > 0) {|      if (false) {
R7 start skips the inspect|FAIL GU14 start checks the labels by inspect first|sandbox/control/guard.mjs|      const inspected = await inspectOwned("container", container.engineId, id);|      const inspected = { Config: { Labels: { [PROJECT_LABEL]: "none" } } };
R7 the inspect ignores the sandbox id|FAIL GU14 start refuses a container labeled for another sandbox id|sandbox/control/guard.mjs|(id === undefined {PIPE}{PIPE} labels?.["com.mindstone.sandbox.id"] === id)|true
removeOrphan takes a name it didn't list|FAIL GU14 removeOrphan of a name the guard didn't list is refused|sandbox/control/guard.mjs|      if (!listed[kind].has(name)) throw|      if (false) throw
remove deletes the network before disconnecting|FAIL GU16 remove's engine calls are stop, disconnect, disconnect, container delete, network delete|sandbox/control/guard.mjs|      if (network && inspected) await disconnectStack(network.engineId, network.name);\n|
R4c a request that bypasses the sink|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|  async function start() {|  async function start() {\n    httpRequest({ socketPath: config.engineSocket, method: "GET", path: `${API}/info` }).end();
R4c the sink bypassed through a built-in module|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|  async function start() {|  async function start() {\n    process.getBuiltinModule("node:net").createConnection(config.engineSocket).end();
R5 a stack id outlives its call|FAIL GU11 no gateway or egress id outlives the call that found it|sandbox/control/guard.mjs|      known.stack.clear();\n|
R7 an install object without the sandbox label counts as a sandbox|FAIL GU14 list leaves out this install's objects that aren't sandboxes|sandbox/control/guard.mjs|labelsOk(labels, id) && labels?.["com.mindstone.sandbox"] === "1";|labelsOk(labels, id);
a stopped-then-connected gateway reads as detached|FAIL GU16 remove disconnects a gateway connected while it was stopped|sandbox/control/guard.mjs| {PIPE}{PIPE} key === networkName);|);
R4c the sink bypassed through another import|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|import { fileURLToPath } from "node:url";|import { fileURLToPath } from "node:url";\nimport * as http from "node:http";
R4c a sandbox container may be connected|FAIL GU19 a connect of a sandbox container is refused with zero bytes written|sandbox/control/guard.mjs|!known.stack.has(checked.body.Container)) throw|!known.stack.has(checked.body.Container) && !known.sandbox.has(checked.body.Container)) throw
R4c the gateway's id may be acted on|FAIL GU19 a delete of the gateway's container is refused with zero bytes written|sandbox/control/guard.mjs|(known.sandbox.has(engineId[2]) {PIPE}{PIPE} (inspectsContainer && known.stack.has(engineId[2])))|(known.sandbox.has(engineId[2]) {PIPE}{PIPE} known.stack.has(engineId[2]))
R7 list keeps another install's objects|FAIL GU14 an engine that ignores the label filter: list still shows only this install's|sandbox/control/guard.mjs|      if (!sandboxLabelsOk(c.Labels)) continue;\n      known.sandbox.add(c.Id);|      known.sandbox.add(c.Id);
R7 removeOrphan skips the container inspect|FAIL GU14 removeOrphan of a container checks its labels by inspect first|sandbox/control/guard.mjs|        await inspectOwned("container", container.engineId);\n|
R7 removeOrphan skips the network inspect|FAIL GU14 removeOrphan of a network checks its labels by inspect first|sandbox/control/guard.mjs|        const inspected = await inspectOwned("network", network.engineId);|        const inspected = { Containers: {} };
R7 removeOrphan skips the volume label check|FAIL GU14 removeOrphan of a volume checks its labels by inspect first|sandbox/control/guard.mjs|      if (inspected.status !== 200 {PIPE}{PIPE} !labelsOk(inspected.json?.Labels)) throw|      if (false) throw
R7 connect skips the inspect|FAIL GU14 connect checks the labels by inspect first|sandbox/control/guard.mjs|      await inspectOwned("network", network.engineId, id);\n      await connectStack(network.engineId, network.name);|      await connectStack(network.engineId, network.name);
R7 disconnect skips the inspect|FAIL GU14 disconnect checks the labels by inspect first|sandbox/control/guard.mjs|      await inspectOwned("network", network.engineId, id);\n      await disconnectStack(network.engineId, network.name);\n      return {};|      await disconnectStack(network.engineId, network.name);\n      return {};
R7 remove skips the container inspect|FAIL GU14 remove checks the labels by inspect first|sandbox/control/guard.mjs|      if (container && await inspectOwned("container", container.engineId, id)) {|      if (container) {
R4 NetworkingConfig isn't checked|FAIL GU15 a template with another sandbox's network in NetworkingConfig is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(body.NetworkingConfig, |  if (false && !deepEqual(body.NetworkingConfig, 
R4 Devices isn't forbidden|FAIL GU15 a template with a device is refused by the invariants|sandbox/control/guard.mjs|"CapAdd", "Devices", "DeviceRequests",|"CapAdd", "DeviceRequests",
R4 Sysctls isn't forbidden|FAIL GU15 a template with Sysctls is refused by the invariants|sandbox/control/guard.mjs|"CgroupParent", "Sysctls", "Annotations",|"CgroupParent", "Annotations",
R4 UsernsMode isn't forbidden|FAIL GU15 a template with UsernsMode host is refused by the invariants|sandbox/control/guard.mjs|"UTSMode", "UsernsMode", "OomScoreAdj",|"UTSMode", "OomScoreAdj",
R4 VolumeDriver isn't forbidden|FAIL GU15 a template with VolumeDriver is refused by the invariants|sandbox/control/guard.mjs|"Binds", "VolumeDriver", "VolumesFrom",|"Binds", "VolumesFrom",
R4 ReadonlyPaths isn't forbidden|FAIL GU15 a template with ReadonlyPaths empty is refused by the invariants|sandbox/control/guard.mjs|"MaskedPaths", "ReadonlyPaths", "GroupAdd",|"MaskedPaths", "GroupAdd",
R4 Cmd isn't forbidden|FAIL GU15 a template with Cmd is refused by the invariants|sandbox/control/guard.mjs|["Entrypoint", "Cmd", "Volumes", "GroupAdd"]|["Entrypoint", "Volumes", "GroupAdd"]
R4 CapDrop isn't checked|FAIL GU15 a template with CapDrop emptied is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(host.CapDrop, ["ALL"])) refuse|  if (false) refuse
R4 a writable root passes|FAIL GU15 a template with a writable root is refused by the invariants|sandbox/control/guard.mjs|  if (host.ReadonlyRootfs !== true) refuse|  if (false) refuse
R4 CgroupnsMode isn't checked|FAIL GU15 a template with CgroupnsMode host is refused by the invariants|sandbox/control/guard.mjs|  if (host.CgroupnsMode !== "private") refuse|  if (false) refuse
R4 Init isn't checked|FAIL GU15 a template with no init is refused by the invariants|sandbox/control/guard.mjs|  if (host.Init !== true) refuse|  if (false) refuse
R4 the restart policy isn't checked|FAIL GU15 a template with a restart policy is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(host.RestartPolicy, { Name: "no" })) refuse|  if (false) refuse
R4 IpcMode isn't checked|FAIL GU15 a template with IpcMode host is refused by the invariants|sandbox/control/guard.mjs|  if (host.IpcMode !== "private") refuse|  if (false) refuse
R4 OomKillDisable isn't checked|FAIL GU15 a template with OomKillDisable is refused by the invariants|sandbox/control/guard.mjs|  if (host.OomKillDisable !== undefined && host.OomKillDisable !== false) refuse|  if (false) refuse
R4 NetworkMode isn't checked|FAIL GU15 a template with another sandbox's network is refused by the invariants|sandbox/control/guard.mjs|  if (host.NetworkMode !== name) refuse|  if (false) refuse
R4 the image isn't checked|FAIL GU15 a template with another image is refused by the invariants|sandbox/control/guard.mjs|  if (body.Image !== imageId) refuse|  if (false) refuse
R4 any runtime passes|FAIL GU15 a template with a runtime the host didn't choose is refused by the invariants|sandbox/control/guard.mjs|  if (Object.hasOwn(host, "Runtime") ?|  if (false && Object.hasOwn(host, "Runtime") ?
R4 swap may differ from memory|FAIL GU15 a template with swap above memory is refused by the invariants|sandbox/control/guard.mjs|  if (host.Memory !== host.MemorySwap) refuse|  if (false) refuse
R4 memory other than the spec's passes|FAIL GU15 a template with memory other than the spec's is refused by the invariants|sandbox/control/guard.mjs|  if (host.Memory !== spec.limits.memoryMb * 1048576 {PIPE}{PIPE} spec.limits.memoryMb > config.ceilings.memoryMb) refuse|  if (false) refuse
R4 CPUs other than the spec's pass|FAIL GU15 a template with CPUs other than the spec's is refused by the invariants|sandbox/control/guard.mjs|  if (host.NanoCpus !== spec.limits.cpus * 1000000000 {PIPE}{PIPE} spec.limits.cpus > config.ceilings.cpus) refuse|  if (false) refuse
R4 pids other than the spec's pass|FAIL GU15 a template with pids other than the spec's is refused by the invariants|sandbox/control/guard.mjs|  if (host.PidsLimit !== spec.limits.pids {PIPE}{PIPE} spec.limits.pids > config.ceilings.pids) refuse|  if (false) refuse
R4 the in-memory folders aren't checked|FAIL GU15 a template with an executable /tmp is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(host.Tmpfs, wantTmpfs)) refuse|  if (false) refuse
R4 the labels aren't checked|FAIL GU15 a template with an extra label is refused by the invariants|sandbox/control/guard.mjs|  if (!deepEqual(body.Labels, wantLabels)) refuse|  if (false) refuse
R4 another token hash passes|FAIL GU15 a template with another token hash is refused by the invariants|sandbox/control/guard.mjs|  if (envValue("SANDBOX_TOKEN_SHA256") !== spec.tokenSha256) refuse|  if (false) refuse
R4 another egress proxy passes|FAIL GU15 a template with another egress proxy is refused by the invariants|sandbox/control/guard.mjs|  if (envValue("MINDSTONE_SANDBOX_EGRESS_PROXY") !== EGRESS_PROXY) refuse|  if (false) refuse
R4 another credential passes|FAIL GU15 a template with another credential is refused by the invariants|sandbox/control/guard.mjs|  if (envValue("MINDSTONE_SANDBOX_EGRESS_CREDENTIAL") !== spec.egressCredential) refuse|  if (false) refuse
R4 another host folder passes|FAIL GU15 the project agent's template with another host folder in SANDBOX_PROJECT_HOST_DIR is refused by the invariants|sandbox/control/guard.mjs|    if (envValue("SANDBOX_PROJECT_HOST_DIR") !== config.projectDir) refuse|    if (false) refuse
R4 another folder identity passes|FAIL GU15 the project agent's template with another folder identity in SANDBOX_PROJECT_EXPECT is refused by the invariants|sandbox/control/guard.mjs|    if (envValue("SANDBOX_PROJECT_EXPECT") !== config.projectId) refuse|    if (false) refuse
the guard's spec check takes any token hash|FAIL GU17 a 65-character token hash is refused by the guard's own spec check|sandbox/control/guard.mjs|  if (!/^[0-9a-f]{64}$/.test(spec.tokenSha256)) throw|  if (false) throw
the guard's spec check takes any credential|FAIL GU17 a 42-character credential is refused by the guard's own spec check|sandbox/control/guard.mjs|  if (!/^[A-Za-z0-9_-]{43}$/.test(spec.egressCredential)) throw|  if (false) throw
R6 limits needn't be enforced|FAIL GU17 an engine without a pids limit: every call answers engine_unsupported|sandbox/control/guard.mjs|  if (info?.MemoryLimit !== true {PIPE}{PIPE} info?.PidsLimit !== true {PIPE}{PIPE} info?.CpuCfsQuota !== true) return|  if (false) return
R12 the guard has no network ceiling|FAIL GU17 the guard refuses a network past the host's ceiling on its own count|sandbox/control/guard.mjs|      if (all.networks.length >= config.maxRunning) throw|      if (false) throw
the project folder on any engine|FAIL GU9 a rootless engine: the project folder is refused|sandbox/control/guard.mjs|      if (spec.project === true && !state.projectEngineOk) throw|      if (false) throw
a stopped gateway reads as detached|FAIL GU16 remove disconnects a stopped gateway too, then deletes the network|sandbox/control/guard.mjs|      if (!(await attached(container, networkId, networkName, role))) continue;|      { const ni = await engineCall({ method: "GET", path: `${API}/networks/${networkId}` }); if (!Object.keys(ni.json?.Containers ?? {}).includes(container)) continue; }
a second connect attaches again|FAIL GU11 a second connect leaves the gateway and egress attached (the engine refuses a second attach)|sandbox/control/guard.mjs|      if (await attached(container, networkId, networkName, role)) continue;\n|
the socket is open to every user|FAIL GU1 the guard's socket is 0660 in the group the guard and the manager share|sandbox/control/guard.mjs|          chmodSync(socketPath, 0o660);{AND} {PIPE}{PIPE} (after.mode & 0o777) !== 0o660|          chmodSync(socketPath, 0o666);{AND}
the guard's config takes no socket group|FAIL GU1 the guard's config names a missing socket group|sandbox/control/guard.mjs|  if (!/^[1-9][0-9]{0,9}$/.test(config.socketGid)) problems.push("MINDSTONE_GUARD_SOCKET_GID");|
a sandbox service mounts the guard's socket|FAIL GU1 no compose file mounts the guard's socket volume in any service but the guard and the manager|deploy/docker/compose.yml|      - skill-files:/skills:ro\n|      - skill-files:/skills:ro\n      - guard-socket:/run/mindstone-guard\n
the engine schema takes any volume|FAIL GU15 a create body that mounts the guard's socket volume is refused by the engine schema|sandbox/control/engine-requests.schema.json|"Source": { "type": "string", "pattern": "^[a-z0-9][a-z0-9_-]{0,62}_skill-files$" },|"Source": { "type": "string" },
the guard serves without the socket's group|FAIL GU1 the guard won't serve with a hex group|sandbox/control/guard.mjs|  if (!/^[1-9][0-9]{0,9}$/.test(String(socketGid ?? ""))) throw|  if (false) throw
the socket keeps the runner's group|FAIL GU1 the guard's socket is 0660 in the group the guard and the manager share|sandbox/control/guard.mjs|          lchownSync(socketPath, process.getuid(), gid);\n{AND} {PIPE}{PIPE} after.gid !== gid|{AND}
the socket is made under the process's umask|FAIL GU1 the guard's socket is the guard's alone until it's given to the group|sandbox/control/guard.mjs|    const mask = process.umask(0o177);|    const mask = process.umask(0o002);
the compose check follows no volumes_from|FAIL GU1 no compose file mounts the guard's socket volume in any service but the guard and the manager|deploy/docker/compose.yml|    hostname: mindstone-gateway\n|    hostname: mindstone-gateway\n    volumes_from:\n      - sandbox\n
the compose check follows no alias|FAIL GU1 no compose file mounts the guard's socket volume in any service but the guard and the manager|deploy/docker/compose.yml|\n  egress:\n|\n  egress: &egress\n
R4c the sink bypassed through an unspaced import|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|import { fileURLToPath } from "node:url";{AND}  async function start() {|import { fileURLToPath } from "node:url";\nimport { createConnection } from"node:net";{AND}  async function start() {\n    createConnection(config.engineSocket).end();
R4c the sink bypassed through a computed process member|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|  async function start() {|  async function start() {\n    process["getBuiltin" + "Module"]("node:net").createConnection(config.engineSocket).end();
R4c the sink bypassed through an escaped name|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|  async function start() {|  async function start() {\n    process.\u0067etBuiltinModule("node:net").createConnection(config.engineSocket).end();
R4c the sink bypassed through the request socket's class|FAIL GU19 the engine socket is opened in one place only|sandbox/control/guard.mjs|  async function start() {|  async function start() {\n    createServer((req) => new req.socket.constructor().connect(config.engineSocket));
R4c the sink bypassed through the contract module|FAIL GU19 the engine socket is opened in one place only|sandbox/control/contract.mjs|import { fileURLToPath } from "node:url";|import { fileURLToPath } from "node:url";\nexport { createConnection } from "node:net";
R4 another sandbox's id passes|FAIL GU15 a template with another sandbox's id in MINDSTONE_SANDBOX_ID is refused by the invariants|sandbox/control/guard.mjs|  if (envValue("MINDSTONE_SANDBOX_ID") !== id) refuse|  if (false) refuse
egress's address outside the subnet is given|FAIL GU21 an address outside the network's subnet: no address, never a guess|sandbox/control/guard.mjs|    if (!IPV4.test(address) {PIPE}{PIPE} !inSubnet(address, subnets[0])) return {};|    if (!IPV4.test(address)) return {};
a network with two IPv4 subnets gives an address|FAIL GU21 a network with two IPv4 subnets: no address, never a guess|sandbox/control/guard.mjs|    if (subnets.length !== 1) return {};|    if (subnets.length < 1) return {};
the address is another member's|FAIL GU21 connect gives egress's address on that network and the network's subnet|sandbox/control/guard.mjs|inspected?.Containers?.[egressId]?.IPv4Address|Object.values(inspected?.Containers ?? {})[0]?.IPv4Address
state gives no image id|FAIL GU21 state gives the image id the guard pinned|sandbox/control/guard.mjs|...(state.serving ? { imageId: state.imageId } : {}), |
list gives no addresses|FAIL GU21 list gives each network's egress address|sandbox/control/guard.mjs|          if (inspected.status === 200) Object.assign(n, egressOnNetwork(inspected.json, egress));\n|
the caseless spellings aren't bound|FAIL GU10 eight read-only .git spellings|sandbox/control/guard.mjs|  const spellings = config.projectCaseless ? GIT_SPELLINGS : [".git"];|  const spellings = [".git"];
the project label isn't pinned|FAIL GU15 the project agent's template with another project label is refused by the invariants|sandbox/control/guard.mjs|    "com.mindstone.sandbox.limits": canonicalLimits(spec.limits),\n    [PROJECT_LABEL]: project ? config.projectId : "none",|    "com.mindstone.sandbox.limits": canonicalLimits(spec.limits),\n    [PROJECT_LABEL]: body.Labels?.[PROJECT_LABEL],
the guard writes none for the project agent|FAIL GU8 ca-8b7bf71d41eeef49e327: the whole body equals the fixture|sandbox/control/guard.mjs|      [PROJECT_LABEL]: project ? config.projectId : "none",{AND}    [PROJECT_LABEL]: project ? config.projectId : "none",\n  };|      [PROJECT_LABEL]: "none",{AND}    [PROJECT_LABEL]: "none",\n  };
state gives no project identity|FAIL GU21 state gives the approved project folder's identity (MINDSTONE_PROJECT_ID), never its path|sandbox/control/guard.mjs|...(state.serving && config.projectDir !== "" ? { projectId: config.projectId } : {}), |
start takes any project label|FAIL GU14 start refuses a container made for another approval|sandbox/control/guard.mjs|      if (!approved) throw new GuardError("project_not_allowed"|      if (false) throw new GuardError("project_not_allowed"
start takes any host folder|FAIL GU14 start refuses a project container whose bind was made from another host folder|sandbox/control/guard.mjs| && label === config.projectId && hostDir === config.projectDir;| && label === config.projectId;
state gives the identity without a folder|FAIL GU21 state gives no project identity when the host approved no folder, even with MINDSTONE_PROJECT_ID set|sandbox/control/guard.mjs|...(state.serving && config.projectDir !== "" ? |...(state.serving ? 
state gives the identity while not serving|FAIL GU21 state gives no project identity while the guard doesn't serve|sandbox/control/guard.mjs|...(state.serving && config.projectDir !== "" ? |...(config.projectDir !== "" ? 
any configured agent gets the approval's label|FAIL GU15 a template with the approval's project label on a configured agent that isn't the project agent is refused by the invariants|sandbox/control/guard.mjs|      [PROJECT_LABEL]: project ? config.projectId : "none",{AND}    [PROJECT_LABEL]: project ? config.projectId : "none",\n  };|      [PROJECT_LABEL]: id.startsWith("ca-") && config.projectDir !== "" ? config.projectId : "none",{AND}    [PROJECT_LABEL]: id.startsWith("ca-") && config.projectDir !== "" ? config.projectId : "none",\n  };
start takes any agent for the approved folder|FAIL GU14 start refuses the project container of an agent the approval has moved away from|sandbox/control/guard.mjs| && id === config.projectAgentSandboxId && label === config.projectId| && label === config.projectId
start takes any container the guard didn't just create|FAIL GU14 a container another guard process created is refused (start_not_allowed), nothing sent|sandbox/control/guard.mjs|      if (createdAt === undefined {PIPE}{PIPE} now() - createdAt > START_WITHIN_MS) throw|      if (false) throw
start takes a container created long ago|FAIL GU14 a container created more than 10 minutes ago is refused (start_not_allowed), nothing sent|sandbox/control/guard.mjs|      if (createdAt === undefined {PIPE}{PIPE} now() - createdAt > START_WITHIN_MS) throw|      if (createdAt === undefined) throw
start can start the same container twice|FAIL GU14 start twice: the second is refused (start_not_allowed), nothing sent|sandbox/control/guard.mjs|      unstarted.delete(container.engineId);\n      if (createdAt|      if (createdAt
A1 the project_not_allowed text without --project-agent default|FAIL GU9 the project_not_allowed refusal says to re-run the installer with --project-agent default|sandbox/control/guard.mjs|"the project folder is mounted only for the agent the host approved (MINDSTONE_PROJECT_AGENT); if that agent is the default agent by another name, re-run the installer with --project-agent default"|"the project folder is mounted only for the agent the host approved"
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
