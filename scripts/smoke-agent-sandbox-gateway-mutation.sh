#!/usr/bin/env bash
# Mutation check for the gateway's per-agent sandbox client (#396, S4): each rule in the TypeScript (the client, the
# tools' lazy endpoint, the inbound rule, the doctor, the index.ts hooks, the Agents page's delete, the config validator,
# the CLI's doctor) is broken in a copy of the tree, the copy is built, and scripts/smoke-agent-sandbox-gateway.sh must
# fail on the row named for that mutant (its FAIL text anywhere in the smoke's output; a failure of some other row only
# is not a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. One mutant at a time, on the smoke's ports (MINDSTONE_SMOKE_PORT_BASE + 101 to + 114). Takes a while.
#
# Before anything is built, every mutant's anchors are checked: each text to find occurs exactly once in its file (in
# order, each edit seeing the ones before it). A mutant that doesn't build, or whose edit isn't in the built file, is
# an error, never a kill. The unmutated copy must pass the smoke first.
# Mutants named "live: ..." need the smoke's real gateway (CL6-live, CL5-live) and "cli: ..." the CLI's doctor (DR3-cli):
# when the unmutated run printed SKIP for that leg (a host that is a container), they are not run and not counted, and
# the run says so.
# MUTANT_FILTER=<regex>: only the mutants whose names match. MUTATION_EXPECT=<n> (default: every mutant run) fails a run
# that kills fewer; a run of none, or one that kills none, fails. MUTATION_SMOKE_LIMIT=<seconds> (default 1500): a smoke
# still running then is stopped, which is not a kill.
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): builds nothing and runs no smoke; only the anchor check.
# The last line says how many of the listed mutants weren't run (not applicable here, or left out by MUTANT_FILTER).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-sandbox-gateway-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent sandbox gateway mutation check =="
LIMIT="${MUTATION_SMOKE_LIMIT:-1500}"

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break,
# {PIPE} is a "|", and {AND} separates several edits of the file, each found exactly once in the text as the edits before
# it left it) | replacement (the same number of {AND} parts). Replacements are plain JavaScript (no type syntax), so each
# can be found in the built file.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
R15 one token for every agent|FAIL GW3 the two agents' tokens differ|packages/mindstone-gateway/src/sandbox-manager-client.ts|    const token = readSecret(tokensDir, id);{AND}    atomicWrite(tokensDir, id, `${fresh.token}|    const token = readSecret(tokensDir, "shared");{AND}    atomicWrite(tokensDir, "shared", `${fresh.token}
R15 the ensure carries the credential's hash|FAIL GW3 each ensure carries its own token's SHA-256|packages/mindstone-gateway/src/sandbox-manager-client.ts|tokenSha256: sha256(secrets.token),|tokenSha256: sha256(secrets.credential),
the credential is the token|FAIL CR a sandbox's credential and token differ|packages/mindstone-gateway/src/sandbox-manager-client.ts|    const fresh = { token: randomBytes(32).toString("base64url"), credential: randomBytes(32).toString("base64url") };|    const one = randomBytes(32).toString("base64url");\n    const fresh = { token: one, credential: one };
the state file holds the credential|FAIL CR no token or credential appears in the client's log lines, audit events or state file|packages/mindstone-gateway/src/sandbox-manager-client.ts|      record("ok", { started: answer.json.started === true });|      record("ok", { started: answer.json.started === true, detail: secrets.credential });
R22 the sandbox id from the session key|FAIL GW5 a turn whose store is helper's ensures helper's sandbox only|packages/mindstone-gateway/src/index.ts|sandboxAgentName(config, paths.agentId) : undefined;|sandboxAgentName(config, turn?.sessionKey?.split(":")[1] ?? paths.agentId) : undefined;
R28 the inbound check removed|FAIL GW7 a connection on a non-loopback local address off the default route is closed on arrival|packages/mindstone-gateway/src/inbound-rule.ts|    if (inboundAllowed(socket.localAddress, allowedNow())) return;|    if (inboundAllowed(socket.localAddress, allowedNow()) {PIPE}{PIPE} socket.localAddress !== undefined) return;
R28 every interface served|FAIL DR4 gateway.inbound passes, naming loopback and 172.30.0.5 only|packages/mindstone-gateway/src/inbound-rule.ts|entry.name !== undefined && routed.has(entry.name)|entry.name !== undefined
R29 the project agent from MINDSTONE_PROJECT_DIR alone|FAIL GW8 with MINDSTONE_PROJECT_DIR and no MINDSTONE_PROJECT_AGENT, every turn sends project:false|packages/mindstone-gateway/src/sandbox-manager-client.ts|  return name && (env.MINDSTONE_PROJECT_DIR ?? "").trim() ? configuredAgentSandboxId(sandboxAgentName(config, name)) : undefined;|  return (env.MINDSTONE_PROJECT_DIR ?? "").trim() ? configuredAgentSandboxId(sandboxAgentName(config, name {PIPE}{PIPE} "default")) : undefined;
R29 the shared sandbox's project kept for every agent|FAIL GW8 helper's turn has no project|packages/mindstone-gateway/src/index.ts|  const { project: _sharedProject, ...rest } = shared;|  const rest = shared;
lazy start removed|FAIL LZ building the turn's options and its tools sends no ensure|packages/mindstone-gateway/src/sandbox-tools.ts|      resolved.catch(() => { resolved = undefined; });\n    }\n    return resolved;\n  };|      resolved.catch(() => { resolved = undefined; });\n    }\n    return resolved;\n  };\n  if (!fixed) void target().catch(() => undefined);
a refused ensure kept for the turn|FAIL LZ after a refused ensure the next tool call asks again|packages/mindstone-gateway/src/sandbox-tools.ts|      resolved.catch(() => { resolved = undefined; });|      resolved.catch(() => undefined);
every tool call ensures|FAIL LZ later tool calls send no ensure|packages/mindstone-gateway/src/sandbox-tools.ts|    if (!resolved) {|    if (!resolved {PIPE}{PIPE} input.commandTimeoutSeconds !== -1) {
the lease not released at turnEnd|FAIL LS after turnEnd a retain is sent that no longer leases its id|packages/mindstone-gateway/src/index.ts|    turnEnd: () => {\n      release?.();\n      release = undefined;\n    },|    turnEnd: () => {\n      release = undefined;\n    },
leased not filtered to ids|FAIL LS with shell tools Off and a lease held|packages/mindstone-gateway/src/sandbox-manager-client.ts|    const leased = [...leases].filter(([id, n]) => n > 0 && ids.has(id)).map(([id]) => id).sort();|    const leased = [...leases].filter(([, n]) => n > 0).map(([id]) => id).sort();
the configured idle time read from the Users' key|FAIL RT idle.configured is sandbox.idleMinutes|packages/mindstone-gateway/src/sandbox-manager-client.ts|  const configured = wholeIn(sandbox.idleMinutes, 0, IDLE_MAX_MINUTES) ? sandbox.idleMinutes : DEFAULT_IDLE_MINUTES;|  const configured = wholeIn(sandbox.userIdleMinutes, 0, IDLE_MAX_MINUTES) ? sandbox.userIdleMinutes : DEFAULT_IDLE_MINUTES;
no retain at start|FAIL RT the client sends a retain at start|packages/mindstone-gateway/src/sandbox-manager-client.ts|    sweepThenRetain("start");|    void sweep();
the generation rises by two|FAIL RT each retain's generation is the last one's plus one|packages/mindstone-gateway/src/sandbox-manager-client.ts|    generation += 1;|    generation += 2;
an ensure carries the next generation|FAIL RT an ensure carries the current generation|packages/mindstone-gateway/src/sandbox-manager-client.ts|        egressCredential: secrets.credential, project, maxRunning, generation,|        egressCredential: secrets.credential, project, maxRunning, generation: generation + 1,
1800 replaced by the config's timeout|FAIL LM a configured agent's ensure sends commandTimeoutSeconds 1800|packages/mindstone-gateway/src/sandbox-manager-client.ts|        action: "ensure", id, limits: configuredAgentLimits(env, project), tokenSha256: sha256(secrets.token),|        action: "ensure", id, limits: { ...configuredAgentLimits(env, project), commandTimeoutSeconds: loaded.config?.sandbox?.commandTimeoutSeconds ?? 300 }, tokenSha256: sha256(secrets.token),
a retain built from a failed read|FAIL P7iii a config that can't be read sends no retain|packages/mindstone-gateway/src/sandbox-manager-client.ts|    if (loaded.error {PIPE}{PIPE} !loaded.config) {\n      // Never a retain from a failed read|    if (!loaded.config) {\n      // Never a retain from a failed read
a sweep built from a failed read|FAIL P7iii a config that can't be read sweeps nothing|packages/mindstone-gateway/src/sandbox-manager-client.ts|    if (loaded.error {PIPE}{PIPE} !loaded.config) { log("[mindstone] sandbox sweep skipped: the config can't be read"); return []; }|    if (!loaded.config) { log("[mindstone] sandbox sweep skipped: the config can't be read"); return []; }
a lists file that can't be read still sweeps|FAIL P7iii a lists file that can't be read sweeps nothing|packages/mindstone-gateway/src/sandbox-manager-client.ts|      try { lists = input.egressLists.read(); } catch { log("[mindstone] sandbox sweep skipped: the sandbox egress lists can't be read"); return []; }|      try { lists = input.egressLists.read(); } catch { lists = { version: 1, agents: {}, owners: {} }; }
shell tools Off deletes the files|FAIL P7i shell tools Off: the sweep deletes no token, credential or sandbox-egress.json entry|packages/mindstone-gateway/src/sandbox-manager-client.ts|  return { keep, sandboxes, retain: sandbox.enabled === true ? sandboxes : [], idle: { configured, users }, maxRunning: Math.max(1, Math.min(wanted, ceiling)) };|  return { keep: sandbox.enabled === true ? keep : [], sandboxes, retain: sandbox.enabled === true ? sandboxes : [], idle: { configured, users }, maxRunning: Math.max(1, Math.min(wanted, ceiling)) };
shell tools Off keeps every sandbox|FAIL P7i shell tools Off sends a retain with no ids|packages/mindstone-gateway/src/sandbox-manager-client.ts|retain: sandbox.enabled === true ? sandboxes : [],|retain: sandboxes,
the sweep touches ua- entries|FAIL P7ii a ua- entry in sandbox-egress.json is never touched|packages/mindstone-gateway/src/sandbox-manager-client.ts|...Object.keys(lists.agents).filter((id) => SANDBOX_ID_CA.test(id))]|...Object.keys(lists.agents)]
over 500 sent truncated|FAIL P7iv over 500 configured agents: no retain is sent|packages/mindstone-gateway/src/sandbox-manager-client.ts|    if (live.retain.length > RETAIN_IDS_MAX) {{AND}ids: live.retain, leased,|    if (false) {{AND}ids: live.retain.slice(0, RETAIN_IDS_MAX), leased,
cli: DR3 the doctor ensures by default|FAIL DR3 mindstone doctor without --sandbox-live sends no ensure|packages/mindstone-cli/src/index.ts|    const liveClient = hasOption(process.argv, "--sandbox-live") && "url" in manager|    const liveClient = "url" in manager
the manager's decided removals not audited|FAIL AU a retain answer's decided idle stop is audited sandbox_removed with reason idle|packages/mindstone-gateway/src/sandbox-manager-client.ts|    for (const entry of decided) { running.delete(entry.id); audit({ action: "sandbox_removed", id: entry.id, reason: entry.reason }); }|    for (const entry of decided) { running.delete(entry.id); }
syncEgress after the ensure|FAIL EG a new credential (default) is synced to the egress proxy before its ensure reaches the manager|packages/mindstone-gateway/src/sandbox-manager-client.ts|    if (secrets.made) {\n      try { input.syncEgress?.(); }{AND}    const address = answer.json.address;|    if (secrets.made && id === "-") {\n      try { input.syncEgress?.(); }{AND}    if (secrets.made) { input.syncEgress?.(); }\n    const address = answer.json.address;
the validator takes maxRunning 0|FAIL VA sandbox.maxRunning 0 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.maxRunning, 1, |!whole(sandbox.maxRunning, 0,
the validator takes maxRunning above the ceiling|FAIL VA sandbox.maxRunning 13 is refused (the ceiling plus one)|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.maxRunning, 1, Number.isSafeInteger(ceiling) && ceiling >= 1 ? ceiling : 16)|!whole(sandbox.maxRunning, 1, Number.isSafeInteger(ceiling) && ceiling >= 1 ? ceiling + 1 : 16)
the validator takes idleMinutes -1|FAIL VA sandbox.idleMinutes -1 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.idleMinutes, 0, 10080)|!whole(sandbox.idleMinutes, -1, 10080)
the validator takes idleMinutes 10081|FAIL VA sandbox.idleMinutes 10081 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.idleMinutes, 0, 10080)|!whole(sandbox.idleMinutes, 0, 10081)
the validator takes a fraction of idleMinutes|FAIL VA sandbox.idleMinutes 1.5 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.idleMinutes, 0, 10080)|!whole(Math.floor(Number(sandbox.idleMinutes)), 0, 10080)
the validator takes userIdleMinutes -1|FAIL VA sandbox.userIdleMinutes -1 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.userIdleMinutes, 0, 10080)|!whole(sandbox.userIdleMinutes, -1, 10080)
the validator takes userIdleMinutes 10081|FAIL VA sandbox.userIdleMinutes 10081 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.userIdleMinutes, 0, 10080)|!whole(sandbox.userIdleMinutes, 0, 10081)
the validator takes a fraction of userIdleMinutes|FAIL VA sandbox.userIdleMinutes 1.5 is refused|packages/mindstone-core/src/wizard/config.ts|!whole(sandbox.userIdleMinutes, 0, 10080)|!whole(Math.floor(Number(sandbox.userIdleMinutes)), 0, 10080)
live: CL6's sweep skipped|FAIL CL6 PATCH /admin/config/agents removing helper: its token, credential and egress entry are gone before the answer|packages/mindstone-gateway/src/index.ts|await activeSandboxManager.afterConfigWrite({ locked: true });|await activeSandboxManager.retain("config_write");
live: CL6's retain skipped|FAIL CL6 PATCH /admin/config/agents removing helper: a retain without its id reached the manager before the answer|packages/mindstone-gateway/src/index.ts|await activeSandboxManager.afterConfigWrite({ locked: true });|await activeSandboxManager.sweep({ locked: true });
afterConfigWrite answers before its retain|FAIL CL6 afterConfigWrite has sent its retain (without helper's id) when it resolves|packages/mindstone-gateway/src/sandbox-manager-client.ts|    await retain("config_write");\n    if (sweepFailure) throw sweepFailure;|    void retain("config_write");\n    if (sweepFailure) throw sweepFailure;
CL5's hook skipped by the Agents page's delete|FAIL CL5 DELETE /admin/agents/helper: the sweep and a retain without helper's id ran before the route answered|packages/mindstone-gateway/src/agents-write.ts|  await deps.sandboxAfterRemoval?.();\n|
live: CL5's hook not wired in the gateway|FAIL CL5 DELETE /admin/agents/helper2 on the gateway: its token, credential and egress entry are gone|packages/mindstone-gateway/src/index.ts|await activeSandboxManager?.afterConfigWrite({ locked: true });|await Promise.resolve(undefined);
DR1 a refused token read as reachable|FAIL DR1 a wrong token (401) fails sandbox.manager|packages/mindstone-gateway/src/sandbox-doctor.ts|    if (response.status === 400) add("pass"|    if (response.status === 400 {PIPE}{PIPE} response.status === 401) add("pass"
DR2 engine_unsupported not seen|FAIL DR2 an ensure refused engine_unsupported fails sandbox.agents|packages/mindstone-gateway/src/sandbox-doctor.ts|entry.outcome === "engine_unsupported");|entry.outcome === "unsupported");
per-agent mode from the URL alone|FAIL NI the manager's URL without a token file: per-agent mode not installed|packages/mindstone-gateway/src/sandbox-manager-client.ts|  if (!url {PIPE}{PIPE} !tokenFile) return { reason: NOT_INSTALLED };|  if (!url && !tokenFile) return { reason: NOT_INSTALLED };
the core doctor drops the reason|FAIL NI the doctor's check reads "Per-agent sandboxes: per-agent mode not installed"|packages/mindstone-core/src/doctor/doctor.ts|`Per-agent sandboxes: ${options.agentSandbox.reason}`|`Per-agent sandboxes: not reported`
cli: doctor's client starts from the clock|FAIL DR3 a sandbox mindstone doctor --sandbox-live started is removed by a gateway retain that doesn't keep it (the generation rule; the manager's 3-minute ensure mark isn't modeled by the stub)|packages/mindstone-cli/src/index.ts|          initialGeneration: 0,\n|
live asks with shell tools Off|FAIL DR3 with live and shell tools Off (sandbox.enabled false) the doctor sends no ensure and says so|packages/mindstone-gateway/src/sandbox-doctor.ts|    if (input.live && input.config?.sandbox?.enabled !== true) {|    if (false && input.live) {
audit not guarded|FAIL AF a turn's ensure whose audit entry can't be written still succeeds|packages/mindstone-gateway/src/sandbox-manager-client.ts|    try { (input.audit ?? (() => {}))(event); } catch (error) { log(`[mindstone] a sandbox audit entry wasn't written (${(error as NodeJS.ErrnoException).code ?? "error"})`); }|    if (input.audit) input.audit(event);
a retain rejects|FAIL AF a retain whose work throws resolves, is logged, and the next retain is sent|packages/mindstone-gateway/src/sandbox-manager-client.ts|        try { await retainOnce(why); } catch (error) { log(`[mindstone] sandbox retain (${why}) failed: ${error instanceof Error ? error.message.slice(0, 200) : "error"}`); }|        await retainOnce(why);
the default agent's alias not normalized|FAIL ID with routing.defaultAgentId main, a turn whose store agentId is main uses default's sandbox|packages/mindstone-gateway/src/sandbox-manager-client.ts|  return typeof alias === "string" && alias !== "" && agentId === alias ? "default" : agentId;|  return typeof alias === "string" && alias === "(never an alias)" ? "default" : agentId;
an unconfigured id gets the shared sandbox|FAIL ID a turn for an id that isn't a configured agent gets no sandbox tools|packages/mindstone-gateway/src/index.ts|  if (audience === "owner" && sandbox && (!activeSandboxManager {PIPE}{PIPE} perAgent)) {|  if (audience === "owner" && sandbox) {
a User store gets a sandbox|FAIL ID a turn on a User store (paths.store user) gets no per-agent sandbox|packages/mindstone-gateway/src/index.ts|activeSandboxManager && config && audience === "owner" && paths.store !== "user" ? sandboxAgentName(|activeSandboxManager && config ? sandboxAgentName(
the validator ignores before|FAIL VA a write that changes only another section, with sandbox.maxRunning 12 stored|packages/mindstone-core/src/wizard/config.ts|options.before === undefined {PIPE}{PIPE} JSON.stringify(sandbox?.[key]) !== JSON.stringify(sandboxBefore?.[key])|options.before === undefined {PIPE}{PIPE} true
no sweep at start|FAIL SW a client's start sweeps an agent removed from the config by hand|packages/mindstone-gateway/src/sandbox-manager-client.ts|    sweepThenRetain("start");|    void retain("start");
no sweep on the periodic tick|FAIL SW the periodic sweep removes an agent taken out of the config by hand after start|packages/mindstone-gateway/src/sandbox-manager-client.ts|    timer = setInterval(() => { sweepThenRetain("periodic"); }|    timer = setInterval(() => { void retain("periodic"); }
the sweep reads the config before the lock|FAIL SW a sweep asked for while a config write holds the lock reads the config after that write|packages/mindstone-gateway/src/sandbox-manager-client.ts|    return underLock(async () => {\n      // The config is read under the lock: a write queued ahead of this sweep may add an agent.\n      const loaded = input.loadConfig();\n      if (loaded.error {PIPE}{PIPE} !loaded.config) { log("[mindstone] sandbox sweep skipped: the config can't be read"); return []; }\n      const keep = new Set(sandboxLiveSet(loaded.config, ceiling).keep);|    const loaded = input.loadConfig();\n    if (loaded.error {PIPE}{PIPE} !loaded.config) { log("[mindstone] sandbox sweep skipped: the config can't be read"); return []; }\n    const keep = new Set(sandboxLiveSet(loaded.config, ceiling).keep);\n    return underLock(async () => {
the sweep deletes an alias's files|FAIL P7ii an agent that becomes the default agent's alias keeps its token, credential and egress approvals|packages/mindstone-gateway/src/sandbox-manager-client.ts|  const keep = [...new Set([...sandboxes, ...Object.keys(config.agents ?? {}).map(configuredAgentSandboxId)])].sort();|  const keep = sandboxes;
doctor doesn't check the network map|FAIL EG doctor's sandbox.egress passes with the manager's network map present, and fails when it is missing|packages/mindstone-gateway/src/sandbox-doctor.ts|  const mapFile = env.MINDSTONE_EGRESS_NETWORK_MAP;\n  if (mapFile) {|  const mapFile = env.MINDSTONE_EGRESS_NETWORK_MAP;\n  if (mapFile && mapFile === "-") {
doctor's map read follows a link|FAIL EG doctor's sandbox.egress fails on a symlink to a real map file (the read follows no link)|packages/mindstone-gateway/src/sandbox-doctor.ts|constants.O_RDONLY {PIPE} constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK|constants.O_RDONLY {PIPE} constants.O_NONBLOCK
doctor's map read blocks on a FIFO|FAIL EG doctor's sandbox.egress fails on a FIFO at the map path, and returns within 5 seconds|packages/mindstone-gateway/src/sandbox-doctor.ts|constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK|constants.O_NOFOLLOW
doctor's map read takes any file of any size|FAIL EG doctor's sandbox.egress fails on a map file over 1 MiB|packages/mindstone-gateway/src/sandbox-doctor.ts|      if (!info.isFile() {PIPE}{PIPE} info.size > 1_048_576) throw new Error("not a small regular file");\n|
doctor counts every key of the map|FAIL EG doctor counts the network map by the proxy's rule|packages/mindstone-gateway/src/sandbox-doctor.ts|.filter(([address, id]) => isIP(address) === 4 && typeof id === "string" && /^(ua-[a-z0-9]{1,37}{PIPE}ca-[0-9a-f]{20})$/.test(id)).length|.filter(([address]) => isIP(address) >= 0).length
doctor reads an unreadable token with an address as not installed|FAIL DR1 the manager's address with a token file that can't be read: installed, sandbox.manager fails|packages/mindstone-gateway/src/sandbox-doctor.ts|    if (env.MINDSTONE_SANDBOX_MANAGER_URL?.trim()) {|    if (env.MINDSTONE_SANDBOX_MANAGER_URL?.trim() === "-") {
live: a cleanup failure fails the config patch|FAIL CF PATCH /admin/config/agents removing helper3, whose cleanup fails, still answers 200|packages/mindstone-gateway/src/index.ts|        try { await activeSandboxManager.afterConfigWrite({ locked: true }); } catch (error) { console.warn(`[mindstone] sandbox cleanup after the config write failed: ${error instanceof Error ? error.message.slice(0, 200) : "error"}`); }|        await activeSandboxManager.afterConfigWrite({ locked: true });
live: a cleanup failure fails the Agents page's delete|FAIL CF DELETE /admin/agents/helper4, whose cleanup fails, still answers 200|packages/mindstone-gateway/src/index.ts|      try { await activeSandboxManager?.afterConfigWrite({ locked: true }); } catch (error) { console.warn(`[mindstone] sandbox cleanup after removing an agent failed: ${error instanceof Error ? error.message.slice(0, 200) : "error"}`); }|      await activeSandboxManager?.afterConfigWrite({ locked: true });
the manager's address not checked|FAIL AD an ensure answered with an address other than sbx-<id> fails the tool call|packages/mindstone-gateway/src/sandbox-manager-client.ts|answer.json.ok === true && address === `sbx-${id}`)|answer.json.ok === true && typeof address === "string")
A1 the default agent's alias kept as the project agent|FAIL ID with MINDSTONE_PROJECT_AGENT=main (the default agent's alias) and a project folder, no turn is sent with project:true|packages/mindstone-gateway/src/sandbox-manager-client.ts|  if (name && sandboxAgentName(config, name) !== name) return undefined;\n|
A1 doctor doesn't warn about the alias|FAIL ID with MINDSTONE_PROJECT_AGENT=main (the default agent's alias), doctor's sandbox.project warns to re-run the installer with --project-agent default|packages/mindstone-gateway/src/sandbox-doctor.ts|input.config && sandboxAgentName(input.config, projectAgent) !== projectAgent) add("warn"|input.config && false) add("warn"
UP2 the not-installed line's old wording|FAIL NI sandbox.agents says how to install per-agent sandboxes and that Users' agents need them for sandboxed tools|packages/mindstone-core/src/doctor/doctor.ts|"per-agent sandboxes give each agent's shell tools a sandbox of its own, which Users' agents need for sandboxed tools: run the installer with --agent-sandboxes. Until then the owner's turns use the stack's shared sandbox, when the install has one"|"the owner's turns use the stack's shared sandbox, when the install has one"
C5 a refused engine shown as accepted|FAIL DE sandbox.engine shows a refused engine with its reason "as recorded at install"|packages/mindstone-core/src/doctor/doctor.ts|engineVerdict === "accepted" ? "accepted" :|engineVerdict ? "accepted" :
C5 the engine record without its time|FAIL DE sandbox.engine shows an accepted engine "as recorded at install", with the time the installer recorded|packages/mindstone-core/src/doctor/doctor.ts|as recorded at install, ${recordedAt}`|as recorded at install, ${recordedAt.slice(0, 10)}`
C3 the overlay-less start not failed|FAIL DE MINDSTONE_AGENT_SANDBOXES=1 with no manager address fails sandbox.manager|packages/mindstone-core/src/doctor/doctor.ts|  if ((env.MINDSTONE_AGENT_SANDBOXES ?? "").trim() === "1" && !(env.MINDSTONE_SANDBOX_MANAGER_URL ?? "").trim()) {|  if ((env.MINDSTONE_AGENT_SANDBOXES ?? "").trim() === "1" && false) {
C8a the ps1 install's hint not chosen|FAIL NI with MINDSTONE_INSTALLER=ps1, sandbox.agents says install-stack.ps1 doesn't set them up and names install-stack.sh|packages/mindstone-core/src/doctor/doctor.ts|(env.MINDSTONE_INSTALLER ?? "").trim() === "ps1"|(env.MINDSTONE_INSTALLER ?? "").trim() === "sh"
A1 a refused reason cut at its semicolon|FAIL DE sandbox.engine shows install-stack.ps1's record off Windows|packages/mindstone-core/src/doctor/doctor.ts|`refused (${engineVerdict.replace(/^refused:/, "")})`|`refused (${engineVerdict.replace(/^refused:/, "").split(";")[0]})`
A1 the ps1's cleared keys not shown as unknown|FAIL DE sandbox.engine shows install-stack.ps1's record on Windows|packages/mindstone-core/src/doctor/doctor.ts|`Docker ${(env.MINDSTONE_ENGINE_VERSION ?? "").trim() {PIPE}{PIPE} "unknown"}`|`Docker ${(env.MINDSTONE_ENGINE_VERSION ?? "").trim()}`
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
if anchors_only; then anchors_finish agent-sandbox-gateway "exactly once"; fi
if [[ ${total} -eq 0 ]]; then echo "Agent sandbox gateway mutation check failed: no mutant is listed."; exit 1; fi
if [[ ${stale} -gt 0 ]]; then echo "Agent sandbox gateway mutation check failed: ${stale} of ${total} mutants have a stale anchor (nothing was built)."; exit 1; fi
echo "anchors: all ${total} mutants match exactly once"
# Full mode builds the tree once per mutant: only inside a test lane on the test host, which sets MINDSTONE_TEST_LANE.
# Anchors-only mode (above) runs anywhere.
if [[ -z "${MINDSTONE_TEST_LANE:-}" ]]; then
  echo "Agent sandbox gateway mutation check refused: full mode runs only inside a test lane on the test host (which sets MINDSTONE_TEST_LANE). Elsewhere, run it with MUTATION_ANCHORS_ONLY=1."
  exit 2
fi

# The copy: everything but node_modules, vendor, .git and the runtime; vendor and node_modules linked, the workspace
# packages linked to the copy's own.
rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
smoke_rc=0
# 0 when the smoke passes, by its own pass line as well as its exit code. smoke_rc: 2 is a port in use, 142 the limit.
run_smoke() {
  smoke_rc=0
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 perl -e 'alarm shift; exec @ARGV' "${LIMIT}" ./scripts/smoke-agent-sandbox-gateway.sh </dev/null >"${WORK}/smoke.log" 2>&1) || smoke_rc=$?
  [[ ${smoke_rc} -eq 0 ]] && grep -qF "Agent sandbox gateway smoke test passed." "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke (exit ${smoke_rc}):"; grep -E '^(FAIL|SKIP)' "${WORK}/smoke.log" | head -20; tail -10 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: the smoke passes"
live_skipped=""
cli_skipped=""
grep -q '^SKIP CL6-live' "${WORK}/smoke.log" && live_skipped=1
grep -q '^SKIP DR3-cli' "${WORK}/smoke.log" && cli_skipped=1

killed=0
ran=0
filtered=0
not_applicable=()
survived=()
broken=()
wrong=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  if [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then filtered=$((filtered + 1)); continue; fi
  if [[ "${name}" == live:* && -n "${live_skipped}" ]]; then not_applicable+=("${name} (the smoke's live gateway leg was skipped here)"); continue; fi
  if [[ "${name}" == cli:* && -n "${cli_skipped}" ]]; then not_applicable+=("${name} (the smoke's CLI leg was skipped here)"); continue; fi
  ran=$((ran + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! why="$(apply "${WORK}/tree/${file}" "${find}" "${replace}" 2>&1)"; then broken+=("${name} (${why})"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: each replacement is in the built file and each original is not (spaces aside).
  if ! why="$(python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY' 2>&1
import re, sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
built = sys.argv[1].replace("/src/", "/dist/")[:-3] + ".js"
norm = lambda text: re.sub(r"\s+", " ", text).strip()
text = norm(open(built).read())
for find, replace in zip(map(unescape, sys.argv[2].split("{AND}")), map(unescape, sys.argv[3].split("{AND}"))):
    if norm(replace) and norm(replace) not in text:
        sys.exit(f"the mutant is not in {built}: {replace[:120]}")
    if text.count(norm(find)) > norm(replace).count(norm(find)):
        sys.exit(f"the original is still in {built}: {find[:120]}")
PY
)"; then broken+=("${name} (${why})"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif [[ ${smoke_rc} -eq 2 ]]; then
    echo "a port the smoke needs is in use: stopping ($(head -3 "${WORK}/smoke.log" | tr '\n' ' '))"
    exit 1
  elif [[ ${smoke_rc} -eq 142 ]]; then
    wrong+=("${name}: the smoke was stopped at the ${LIMIT} s limit")
    echo "STOPPED AT THE LIMIT: ${name}"
  elif grep -qF -- "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${expect}]"
  else
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "NOT KILLED BY NAME: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#not_applicable[@]} -gt 0 ]]; then printf 'NOT APPLICABLE HERE (not run, not counted): %s\n' "${not_applicable[@]}"; fi
# Every pass or fail line says how many of the listed mutants didn't run, so a run of some never reads as a run of all.
not_run=$((total - ran))
not_run_text="${not_run} of ${total} listed mutants not run (${#not_applicable[@]} not applicable here, ${filtered} left out by MUTANT_FILTER)"
# A run of no mutants, or one that killed none, proves nothing.
if [[ ${ran} -eq 0 ]]; then echo "Agent sandbox gateway mutation check failed: no mutant ran (check MUTANT_FILTER)."; exit 1; fi
if [[ ${killed} -eq 0 ]]; then echo "Agent sandbox gateway mutation check failed: no mutant was killed."; exit 1; fi
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'NOT KILLED BY NAME: %s\n' "${wrong[@]}"; fi
expect_kills="${MUTATION_EXPECT:-${ran}}"
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 || ${killed} -lt ${expect_kills} ]]; then
  echo "Agent sandbox gateway mutation check failed: ${killed} of ${ran} killed by name (${expect_kills} expected), ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} not killed by name; ${not_run_text}."
  exit 1
fi
echo "Agent sandbox gateway mutation check passed: all ${killed} mutants run were killed by the row named for them; ${not_run_text}."
