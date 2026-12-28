#!/usr/bin/env bash
# Mutation check for the agent paths (#391): each rule is turned off or moved in a copy of the tree, the copy is built,
# and scripts/smoke-agent-paths.sh must fail on the check named for that mutant (its first FAIL line must contain the
# mutant's expected text). A mutant that leaves the smoke green, or that fails some other check first, fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+100), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agent-paths-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent paths mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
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
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-paths.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Agent paths smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# Retired with #391's second slice, with reasons:
# - "P3 the test switch not reported by the doctor" and "P6 the blanket refusal of User agents dropped": the test switch
#   and the blanket refusal are gone; the owner check replaces them (its mutants are in smoke-user-agents-mutation.sh;
#   "P6 the removed test switch's variable bypasses the owner check" and "P3 the Users' agents identity line passes without a usable Console key" here).
# - "M3 a connector reads its rotation from the default store": a connector can no longer run as a User agent (it owns
#   none), so its rotation is only ever read from the default store; G5 now checks the refusal ("G5 a connector runs a
#   listed User agent").
# - "S2-A delegation re-allowed for a User agent turn": the turn's capabilities are now the one gate; its mutant ("T5
#   delegation for a User agent turn") is killed in smoke-user-agents-mutation.sh, on a host whose settings would offer
#   delegation to a User agent.
# - "P2 a folder in another case taken as the store" as realpathSync.native swapped for realpathSync (which returns the
#   name as given, as Linux's realpath does): the store is now found by its exact name in the agents folder first
#   (agentFolder), so that swap alone survives by design; the case rule is mutated at the lookup instead (the P2 of that
#   name below), and the lookup's own rule in smoke-user-agents-routes-mutation.sh (U33f, U33g). The guarantee that
#   swap stood for (an entry this disk opens under the agent's id but stores under another name is never its store)
#   now lives in U2's fold cases ("ua-ss1" with "ua-ß1" in its place, and "ſ", "ﬁ"), which check what the store reads
#   and writes in the other folder; "P2 the folder lookup doesn't ask the disk" below is killed by them, and U33i in
#   smoke-user-agents-routes-mutation.sh by UR2's.
# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
P1 the default store moved under agents/|packages/mindstone-core/src/paths/agent.ts|agentRoot: base.dataDir, install: base|agentRoot: join(base.dataDir, "agents", "ua-default"), install: base|FAIL U1: no path settings, no overrides, agent default: the per-agent data folder
P1 one helper path moved (working notes)|packages/mindstone-core/src/memory/working-note.ts|  return join(agentDataDir(paths), "working-notes");|  return join(agentDataDir(paths), "working-note");|: working note:
P1 the classification sidecar moved|packages/mindstone-core/src/classification/sidecar.ts|"classification");|"classifications");|the classification sidecar is not in
P1 the agent-saves ledger moved|packages/mindstone-core/src/memory/agent-saves.ts|  return join(agentDataDir(paths), "agent-saves", |  return join(agentDataDir(paths), "agent-save", |: agent-saves ledger:
P1 the memory.files overrides dropped for the default store too|packages/mindstone-core/src/memory/file-memory.ts|  const overrides = isUserAgentStore(paths) ? {} : filesConfig;|  const overrides = (process.env.NEVER_MUT === "1" ? filesConfig : {});|memory discovery did not find
P1 the default store's Pi sessions moved|packages/mindstone-gateway/src/index.ts|turn?.paths ?? defaultAgentPaths(runtimePathsFromEnv());|turn?.paths ?? defaultAgentPaths({ ...runtimePathsFromEnv(), piSessionDir: "/tmp/elsewhere" });|: Pi sessions:
P2 the id pattern check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!USER_AGENT_ID.test(id)) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };|  if (false) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };|FAIL U2: "ua-ABC": refused as
P2 the multiUser check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!on) return { ok: false, error: new AgentPathsError("multi_user_off", id) };|  if (false) return { ok: false, error: new AgentPathsError("multi_user_off", id) };|FAIL U2: "ua-abc1" (off) got a store
P2 the agent index check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!readUserAgentIndex(base.dataDir).agents.some((agent) => agent.id === id)) return|  if (false) return|FAIL U2: "ua-zzz9" (on) got a store
P2 the memory.files override applied to a User agent|packages/mindstone-core/src/memory/file-memory.ts|isUserAgentStore(paths) ? undefined : filesConfig.memoryDir|filesConfig.memoryDir|FAIL U2: learned memories is outside the agent folder
P2 a ua- config key runs with multiUser on|packages/mindstone-core/src/paths/agent.ts|  if (!on && isConfiguredAgentId(options.config, id))|  if (isConfiguredAgentId(options.config, id))|FAIL U2: a ua- config key runs with multiUser on
P2 index entries not checked (a bad id listed)|packages/mindstone-core/src/paths/agent.ts|    if (typeof entry.id !== "string" {PIPE}{PIPE} !USER_AGENT_ID.test(entry.id)) return problems.push|    if (typeof entry.id !== "string") return problems.push|FAIL U3: the index:
P2 a linked agent folder not refused (one confinement root)|packages/mindstone-core/src/paths/agent.ts|  if (!storeStaysInPlace(join(base.dataDir, "agents"), paths.agentRoot, id)) return|  if (false) return|FAIL U2: ua-out1: a linked agent folder was not refused
P2 a link to another agent's folder allowed|packages/mindstone-core/src/paths/agent.ts|    if (root !== join(realpathSync.native(agentsDir), id)) return false;|    if (!root.startsWith(realpathSync.native(agentsDir))) return false;|FAIL U2: ua-alias: a linked agent folder was not refused
P3 the marker version not checked|packages/mindstone-core/src/paths/agent.ts|  if (marker.version !== MULTI_USER_MIGRATION_VERSION) return { state: "bad"|  if (false) return { state: "bad"|FAIL U3: a marker with version 2 is not bad
P3 a fresh install warns (P5)|packages/mindstone-core/src/doctor/doctor.ts|    else if (!on) check(checks, "pass", "multiUser.migration"|    else if (!on) check(checks, "warn", "multiUser.migration"|FAIL U3: a fresh install:
P3 on with no marker passes|packages/mindstone-core/src/doctor/doctor.ts|    else if (marker.state === "absent") check(checks, "warn", "multiUser.migration"|    else if (marker.state === "absent") check(checks, "pass", "multiUser.migration"|FAIL U3: on with no marker is not a warning
F3 the reserved prefix rule dropped|packages/mindstone-core/src/wizard/config.ts|  issues.push(...configReservedAgentIdIssues(config, options.before));|  void configReservedAgentIdIssues;|FAIL U3: a new ua- agent key was accepted
F3 an existing ua- key blocks every save|packages/mindstone-core/src/paths/agent.ts|hasReservedPrefix(key) && (checkAll {PIPE}{PIPE} !Object.hasOwn(hadKeys, key))|hasReservedPrefix(key)|FAIL U3: an existing ua- key blocked an unrelated save
F3 the doctor quiet about an existing ua- key|packages/mindstone-core/src/doctor/doctor.ts|    if (reserved > 0 && !on) check(|    if (reserved > 99 && !on) check(|FAIL U3: an existing ua- key with multiUser off is not a warning
F3 a ua- default agent id accepted|packages/mindstone-core/src/paths/agent.ts|  if (typeof defaultId === "string" && hasReservedPrefix(defaultId) && (checkAll {PIPE}{PIPE} defaultId !== hadDefault)) {|  if (false) {|FAIL U3: a new ua- default agent id was accepted
P4 one queue for every store|packages/mindstone-core/src/paths/agent.ts|  return agent.store === "user" ? agent.agentId : DEFAULT_AGENT_ID;|  return DEFAULT_AGENT_ID;|FAIL U2: ua-abc1 is not its own store
P6 a refusal thrown instead of returned|packages/mindstone-gateway/src/index.ts|  if (!resolved.ok) return resolved;\n  if (resolved.paths.store !== "user") return resolved;|  if (!resolved.ok) throw resolved.error;\n  if (resolved.paths.store !== "user") return resolved;|FAIL U5: turnAgentStore threw
P6 the REST turn entry point skips the refusal|packages/mindstone-gateway/src/index.ts|    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/send|    const store = turnAgentStore("default", loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/send|FAIL G1: REST turn for ua-ABC
P6 the responses entry point skips the refusal (R1)|packages/mindstone-gateway/src/index.ts|    const store = turnAgentStore(agentId, loadedConfig.config, caller.caller);\n    if (!store.ok) { // openai responses|    const store = turnAgentStore("default", loadedConfig.config, caller.caller);\n    if (!store.ok) { // openai responses|FAIL G1: responses for ua-ABC
P6 the refusal body says why|packages/mindstone-gateway/src/index.ts|      sendJson(res, 404, AGENT_UNAVAILABLE_BODY);\n      return;\n    }\n    const restLabel|      sendJson(res, 404, { ...AGENT_UNAVAILABLE_BODY, detail: JSON.stringify(turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER)).length });\n      return;\n    }\n    const restLabel|FAIL G2: the rest refusal for multi_user_off differs
S2-2 REST chat/inject takes any agent|packages/mindstone-gateway/src/index.ts|    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/inject|    const store = turnAgentStore("default", loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/inject|FAIL G1: REST chat/inject for ua-ABC
S2-2 RPC chat.history reads for any agent|packages/mindstone-gateway/src/index.ts|    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|    const store = turnAgentStore("default", loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|FAIL G1: RPC chat.history for ua-ABC
S2-1 chat completions stores the message in the default store|packages/mindstone-gateway/src/index.ts|        ...(messageLabel ? { classification: messageLabel } : {}),\n      }, { paths: store.paths });|        ...(messageLabel ? { classification: messageLabel } : {}),\n      }, { paths: defaultAgentPaths() });|FAIL G3: the User agent store has no message
R2 the turn reads the default store transcript|packages/mindstone-gateway/src/index.ts|  const entries = readTranscriptEntries(input.sessionKey, { paths: agentPaths });|  const entries = readTranscriptEntries(input.sessionKey, { paths: defaultAgentPaths() });|FAIL G3: the User agent store has no decision
R3 learning queued without the turn store|packages/mindstone-gateway/src/index.ts|        memoryLearning.enqueue({\n          config: input.config,\n          paths: agentPaths,|        memoryLearning.enqueue({\n          config: input.config,|FAIL G3: the User agent store has no decision
R4 the recall index queued on the default store|packages/mindstone-gateway/src/index.ts|    queueRecallIndex(input.config, agentPaths, input.sessionKey);|    queueRecallIndex(input.config, defaultAgentPaths(), input.sessionKey);|FAIL G3: the User agent store has no turnIndexed
S2-B the web tools read the default store level|packages/mindstone-gateway/src/web-tools.ts|    const now = sidecarLevel(policy, readConversationSidecar(sessionKey, paths ? { paths } : {}));|    const now = sidecarLevel(policy, readConversationSidecar(sessionKey));|FAIL U6: a User agent turn made the default store conversation key
P2 a link inside the agent folder followed|packages/mindstone-core/src/paths/agent.ts|  for (const entry of USER_AGENT_STORE_ENTRIES) {|  for (const entry of USER_AGENT_STORE_ENTRIES.slice(0, 0)) {|FAIL U2: ua-deep1: a store folder that is a link was not refused
P2 a folder in another case taken as the store|packages/mindstone-core/src/paths/agent.ts|  if (!found.ok) return found.reason === "missing";|  if (!found.ok) return found.reason !== "unreadable";|FAIL U2: ua-case1: a folder named in another case was taken as its store
P2 the folder lookup doesn't ask the disk|packages/mindstone-core/src/paths/agent-folder.ts|  try {\n    lstatSync(join(agentsDir, id));\n    return { ok: false, reason: "case_twin" };\n  } catch (error) {\n    const code = (error as NodeJS.ErrnoException).code;\n    // ENAMETOOLONG: a name this disk can't store can't be stored under another spelling either.\n    return { ok: false, reason: code === "ENOENT" {PIPE}{PIPE} code === "ENAMETOOLONG" ? "missing" : "unreadable" };\n  }\n}|  void lstatSync;\n  return match;\n}|FAIL U2: ua-ss1: its store reached
F3 the reserved prefix case-sensitive|packages/mindstone-core/src/paths/agent.ts|  return id.toLowerCase().startsWith(USER_AGENT_ID_PREFIX);|  return id.startsWith(USER_AGENT_ID_PREFIX);|FAIL U2: UA-abc1 with multiUser on was not refused
C1 a connector skips the refusal|packages/mindstone-gateway/src/index.ts|  const store = userTurn ? userTurn.store : turnAgentStore(agentId, ctx.config, INSTALL_CALLER);\n  if (!store.ok) {\n    console.warn(|  const store = userTurn ? userTurn.store : turnAgentStore("default", ctx.config, INSTALL_CALLER);\n  if (!store.ok) {\n    console.warn(|FAIL G4: the connector did not refuse its unlisted default agent
PW the prompt window reads the default store|packages/mindstone-gateway/src/index.ts|  const entries = input.entries ?? readTranscriptEntries(input.sessionKey, { paths: input.paths });|  const entries = input.entries ?? readTranscriptEntries(input.sessionKey, { paths: defaultAgentPaths() });|FAIL G4: the prompt window was read from another store
S2-1 the core chat turn runs a User agent id|packages/mindstone-core/src/chat/run.ts|  if (resolved.paths.store === "user") throw new AgentPathsError("not_allowed", input.agentId);|  void resolved;|FAIL U7: the core chat turn ran for
S2-1 the core chat turn runs an unlisted ua- id|packages/mindstone-core/src/chat/run.ts|  if (!resolved.ok) throw resolved.error;\n  if (resolved.paths.store === "user")|  if (!resolved.ok && process.env.NEVER_MUT === "1") throw resolved.error;\n  if (resolved.ok && resolved.paths.store === "user")|FAIL U7: the core chat turn ran for
S2-2 proposal events written to the default store|packages/mindstone-gateway/src/index.ts|      paths: agentPaths,\n      replyText,|      replyText,|FAIL G3: the User agent store has no approval proposed event
P2 the prefix in another case not refused with multiUser on|packages/mindstone-core/src/paths/agent.ts|  if (on && hasReservedPrefix(id) && !id.startsWith(USER_AGENT_ID_PREFIX)) return|  if (false) return|FAIL U2: UA-abc1 with multiUser on was not refused
M1 the web tools refusal event named by the default store key|packages/mindstone-gateway/src/web-tools.ts|conversationHmac(input.sessionKey, input.paths ? { paths: input.paths } : {})|conversationHmac(input.sessionKey)|FAIL U6: a User agent turn made the default store conversation key
M2 the kb_search line written to the default store|packages/mindstone-gateway/src/kb-search-tool.ts|      logRecallUsage("manual", query, hits.slice(0, shown), new Set(), turn.paths);|      logRecallUsage("manual", query, hits.slice(0, shown), new Set());|FAIL U8: the kb_search line is not in the turn store
P6 the removed test switch's variable bypasses the owner check|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return process.env.MINDSTONE_TEST_USER_AGENT_TURNS === "1" {PIPE}{PIPE} (record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey);|FAIL U5: the variable of the removed test switch let a User agent through
P3 the Users' agents identity line passes without a usable Console key|packages/mindstone-core/src/doctor/doctor.ts|      if (consoleIdentityEnforced(config) && !consoleIdentityLockedOut(config)) {|      if (consoleIdentityEnforced(config)) {|FAIL U3: on with no Console key: the doctor does not fail saying the user cannot be verified
G5 a connector runs a listed User agent|packages/mindstone-gateway/src/index.ts|  const store = userTurn ? userTurn.store : turnAgentStore(agentId, ctx.config, INSTALL_CALLER);|  const store = userTurn ? userTurn.store : tryPathsForAgent(agentId, { config: ctx.config });|FAIL G5: 
M2b kb_search reads the install knowledge bases for a User agent|packages/mindstone-gateway/src/kb-search-tool.ts|      const recall = turnRecall(turn, embedder);|      const recall = discoverKnowledgebaseRecall((await import("@mindstone-agent/core")).knowledgebasesForTurn({ config, paths: (await import("@mindstone-agent/core")).defaultAgentPaths(), audience: "owner", components: {} }), { paths: (await import("@mindstone-agent/core")).defaultAgentPaths(), ...(embedder ? { embedder } : {}) });|FAIL U8: a User agent searched the install knowledge bases
EOT

killed=0
ran=0
survived=()
broken=()
wrong=()
# FOLD_ONLY mutants (the folder lookup that doesn't ask the disk) are only observable where the disk folds "ß" to "ss"
# (macOS APFS and Linux casefold do): there U2's fold cases are refused by the disk alone. Elsewhere each is reported
# not applicable, left out of the count and never counted as killed. The probe is U2's own: `ua-ß1` is made under
# TMPDIR (where the smoke's folders are), and the disk folds when `ua-ss1` then exists.
FOLD_ONLY="|P2 the folder lookup doesn't ask the disk|"
SHARP_S_NAME="ua-$(printf '\303\237')1"
mkdir "${WORK}/${SHARP_S_NAME}"
FOLDS_SS=0
[[ -e "${WORK}/ua-ss1" ]] && FOLDS_SS=1
rmdir "${WORK}/${SHARP_S_NAME}"
not_applicable=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  if ! anchors_only && [[ "${FOLD_ONLY}" == *"|${name}|"* && "${FOLDS_SS}" -eq 0 ]]; then
    not_applicable+=("${name}")
    echo "NOT APPLICABLE: ${name} on a filesystem that doesn't fold \"ß\" to \"ss\" (the two are different folders here)"
    continue
  fi
  ran=$((ran + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif [[ -z "${expect}" ]] || ! grep -m1 -E '^FAIL' "${WORK}/smoke.log" | grep -qF -- "${expect}"; then
    # The smoke failed, but not on the check this mutant is for (or its first failure isn't that check): not a kill.
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "WRONG CHECK: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UG][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish agent-paths "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "Agent paths mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "Agent paths mutation check passed: all ${killed} mutants killed.${not_applicable[0]:+ Not applicable here: ${not_applicable[*]}.}"
