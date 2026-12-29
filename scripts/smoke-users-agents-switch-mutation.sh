#!/usr/bin/env bash
# Mutation check for the Users' agents switch (#555, slice A): each guarantee is turned off
# in a copy of the tree, the copy is built, and scripts/smoke-users-agents-switch.sh must fail on the check named for that mutant (its first FAIL line must contain the
# mutant's expected text). A mutant that leaves the smoke green, or that fails some other check first, fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+152), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-users-agents-switch-mutation.XXXXXX")"
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap (and $? reads 0 inside it), so a run that didn't reach its end is a failure here unless it exited non-zero itself.
trap 'status=$?; rm -rf "${WORK}"; if [[ "${status}" -eq 0 && "${REACHED_END:-}" != "1" ]]; then echo "Users agents switch mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Users agents switch mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-users-agents-switch.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Users agents switch smoke test passed.$" "${WORK}/smoke.log"
}


# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill). After the build, the
# mutated file's built JavaScript must pass `node --check`; a mutant that fails it is broken, never killed.
#
# Equivalent mutants, kept and marked (#555):
# - M6 (the host-only rule dropped) is killed only by a `multiUser` key carried inside another section
#   (`channels.multiUser`), which nothing reads: a generic PATCH writes only `<section>.*`, so it can never reach the
#   top-level flag. The lock on the flag itself is the section exclusion, M6b. M6 shows the nested refusal holds, not
#   extra protection for the switch.
# - The Console's verified-key check for turning off and for the cap (core planUsersAgentsChange, `facts.source ===
#   "console"` for a change that isn't a turn-on) isn't mutated here: it is equivalent live. Every unsigned way to reach
#   the route is stopped first by signed identity's enforcement (#394: 401 for unsigned identity headers while a key is
#   set or the switch is on) or by the admin gate (403 without the admin role), so only a direct core call could see it.
# - M2b (any verified key id accepted) is killed only by R2b's direct core call, for the same reason: the gateway
#   verifies a signature only with the keys it has, so over HTTP no request carries a key id it doesn't hold.
#
# Since #779 the provider step answers the service token's exact mindstone/ua- model on Pi (Pi doesn't have it), so M3's
# fallback is refused there, without the off answer, and M15's off store is reached first by RR3's /chat/send control.
# The turn id rule (#779): one mutant per rule and route (MA1, MU1-MU4, MK1, MP1, MC1, MR1-MR3) and one per spelling
# (MS1-MS6, each a normalization of the model that makes that spelling read as the id it spells). MRA puts the
# configured early return back above the removed-agents read (RU4b counts the reads); MA2 matches the owner's list in
# any case (RM's mindstone/Mock row wants the list's own answer). M19 is killed by
# RM's mindstone/Mock row and M21 by RA1, each of which wants the list's own answer: since the mock has a model lookup, an
# unlisted mindstone/ model the mock doesn't have is refused by the provider step as well as by the list, so a row shows
# the list's rule only by its answer, or by an id the provider has (RQ5).
#
# Not here, with reasons:
# - the switch's file lock itself: R12's CLI writes while the lock is free (during the Console's migration, between
#   the two locked steps), and M18 shows the re-plan keeps that write; a writer inside one of the short locked steps
#   would need another process at that exact moment. The gateway's own writes are serialized by the admin write lock.
# - the signed-request requirement for the route on its own: with a Console key set the gateway's identity check
#   refuses an unsigned request naming a user before any route runs (smoke-signed-identity's mutants), and the route's
#   own kid test is M2b.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
M1 the migration skipped (no marker written)|packages/mindstone-core/src/multi-user/switch.ts|  if (ran {PIPE}{PIPE} read.state === "absent") {|  if (false) {|FAIL R1: no migration marker
M2 no key check (the usable-key test removed)|packages/mindstone-core/src/multi-user/switch.ts|  if (consoleKey && usable < 1) return refusal(|  if (false) return refusal(|FAIL R2: turned on without a Console key
M2b the key id not checked (only the key count tested)|packages/mindstone-core/src/multi-user/switch.ts|    if (!verified {PIPE}{PIPE} !configuredConsoleKeyIds(current).includes(verified)) return refusal(|    if (!verified) return refusal(|FAIL R2b: a request verified with 0123456789abcdef was accepted
M3 the fallback to the default agent put back (off, an exact ua- model answers as default)|packages/mindstone-gateway/src/index.ts|  if (m && !multiUserEnabled(config) && m[1].startsWith("ua-") && !(config?.agents && Object.prototype.hasOwnProperty.call(config.agents, m[1]))) return NOT_A_USER_AGENT_ID;|  if (false) return NOT_A_USER_AGENT_ID;|FAIL R3m: exact: the answer doesn't say Users' agents are off
M3b the readable off refusal dropped (the generic refusal instead)|packages/mindstone-gateway/src/index.ts|  if (agentId === NOT_A_USER_AGENT_ID && !multiUserEnabled(config)) removed = {|  if (false) removed = {|FAIL R3m: exact: the answer doesn't say Users' agents are off
M4 the cap not written|packages/mindstone-core/src/multi-user/switch.ts|multiUser.maxAgentsPerUser = change.maxAgentsPerUser;|multiUser.maxAgentsPerUser = stored.maxAgentsPerUser;|FAIL R4: cap unchanged
M5 the limit off by one|packages/mindstone-core/src/wizard/config.ts|maxAgents > MAX_AGENTS_PER_USER_LIMIT)) issues.push|maxAgents > MAX_AGENTS_PER_USER_LIMIT + 1)) issues.push|FAIL R5: 1001 accepted
M6 EQUIVALENT for the flag: the host-only rule dropped (killed only through a nested key, see the header)|packages/mindstone-gateway/src/index.ts|  /^(.+\.)?multiUser(\.{PIPE}$)/,\n|\n|FAIL R6: a multiUser key carried in
M6b multiUser an editable section|packages/mindstone-gateway/src/admin-api.ts|  "workspace",\n]|  "workspace",\n  "multiUser",\n]|FAIL R6: a generic write of multiUser.enabled answered
M7 the advanced-settings permission not checked|packages/mindstone-gateway/src/users-agents-api.ts|    if (!deps.advancedSettings()) return refuse(403,|    if (false) return refuse(403,|FAIL R7: without the advanced-settings permission
M8 the bootId never changes|packages/mindstone-gateway/src/index.ts|const GATEWAY_BOOT_ID = randomUUID();|const GATEWAY_BOOT_ID = "00000000-0000-4000-8000-000000000000";|FAIL R8: bootId unchanged across a restart
M8b the doctor's answer without the bootId|packages/mindstone-gateway/src/index.ts|      bootId: GATEWAY_BOOT_ID,\n      report: {|      report: {|FAIL R8: the doctor's answer doesn't carry the new bootId
M8c the restart's answer without the bootId|packages/mindstone-gateway/src/index.ts|startedAt: GATEWAY_STARTED_AT, bootId: GATEWAY_BOOT_ID });|startedAt: GATEWAY_STARTED_AT });|FAIL R8: the restart didn't answer the old bootId
M9 the CLI writes the config directly (no plan)|packages/mindstone-cli/src/index.ts|  const result = await applyUsersAgentsChange({\n    configPath,|  writeMindStoneConfig(configPath, { ...(loaded.config ?? {}), multiUser: { ...(loaded.config?.multiUser ?? {}), enabled: change.enabled } });\n  const result = await applyUsersAgentsChange({\n    configPath,|FAIL R9b: CLI turned on without a key
M12 the flag written before the migration|packages/mindstone-core/src/multi-user/switch.ts|  const first = withFileLock(lockPath, "the Users' agents setting", planNow);{AND}  if (!plan.ok) return refused(plan);\n|  const first = withFileLock(lockPath, "the Users' agents setting", () => { const p = planNow(); if (p.ok) writeMindStoneConfig(configPath, p.next); return p; });{AND}  if (!plan.ok) return refused(plan);\n  Object.assign(plan, { before: first.before, actions: first.actions });\n|FAIL R12: /user answered mid-migration
M13 the CLI's audit line in another shape|packages/mindstone-core/src/multi-user/switch.ts|JSON.stringify({ at: now.toISOString(), ...event })|JSON.stringify({ ...event })|FAIL R13: the CLI's audit line shape differs
M14 ua- config ids not refused|packages/mindstone-core/src/multi-user/switch.ts|    if (reservedConfigAgentIdCount(current) > 0) return refusal(|    if (false) return refusal(|FAIL P: a ua-old config id
M14b the turn pause variable not refused|packages/mindstone-core/src/multi-user/switch.ts|    if ((facts.env ?? process.env).MINDSTONE_TEST_TURN_PAUSE_FILE) return refusal(|    if (false) return refusal(|FAIL P: the turn pause variable
M14c a bad marker not refused|packages/mindstone-core/src/multi-user/switch.ts|    if (readMultiUserMigrationMarker(dataDir).state === "bad") return refusal(|    if (false) return refusal(|FAIL P: a bad marker
M3c the off answer's stream sent as plain JSON|packages/mindstone-gateway/src/index.ts|        if (input.stream === true) {\n          sendOpenAiStream(res, { id: noticeId, model: noticeModel, content: caller.removed.text });|        if (process.env.NEVER_MUT === "1") {\n          sendOpenAiStream(res, { id: noticeId, model: noticeModel, content: caller.removed.text });|FAIL R3m: the refusal's stream form (exact)
M15 off, a User agent's id falls back to the default store|packages/mindstone-core/src/paths/agent.ts|  if (!on) return { ok: false, error: new AgentPathsError("multi_user_off", id) };|  if (!on) return { ok: true, paths: { ...defaultAgentPaths(base), agentId: id } };|FAIL RR: RR3 /chat/send agentId "ua-abc123" (off) (mock): answered
M16 the CLI needs a key to turn off|packages/mindstone-core/src/multi-user/switch.ts|  const consoleKey = facts.source === "console" {PIPE}{PIPE} change.enabled === true;|  const consoleKey = true;|FAIL R9e: the CLI couldn't turn off with the Console key removed
M17 the CLI ignores --dry-run|packages/mindstone-cli/src/index.ts|  if (dryRun) {\n    // Plans only|  if (process.env.NEVER_MUT === "1") {\n    // Plans only|FAIL R9f: --dry-run wrote
M18 the write uses the first plan (no re-plan)|packages/mindstone-core/src/multi-user/switch.ts|    const again = planNow();|    const again = first;|FAIL R12: a CLI change made during the migration was lost
M19 the default-agent fallback restored for the service token and Admins (Rule A off)|packages/mindstone-gateway/src/index.ts|  if (audience === "owner" && !removed && namesUnlistedId(config, listedModelIds(|  if (false && audience === "owner" && !removed && namesUnlistedId(config, listedModelIds(|FAIL RM: mindstone/Mock was not refused by the model list
M17b --dry-run --json applies the change|packages/mindstone-cli/src/index.ts|  if (dryRun) {\n    // Plans only|  if (dryRun && !json) {\n    // Plans only|FAIL R9f: --dry-run --json wrote (on)
M20 title and summary requests skip the metadata.agentId check (the order before #555's fix)|packages/mindstone-gateway/src/index.ts|namesUnlistedId(config, listedModelIds(config, "owner", caller), titleOrSummary ? "mindstone/default" : model, metadata.agentId)|!titleOrSummary && namesUnlistedId(config, listedModelIds(config, "owner", caller), model, metadata.agentId)|FAIL R3t: mindstone/title, service token, metadata.agentId zq-7x9q: not refused
M21 the title and summary exemption on every route|packages/mindstone-gateway/src/index.ts|  const titleOrSummary = channel === "openai-chat-completions" && (|  const titleOrSummary = (|FAIL RM: RA1 responses mindstone/title
M22 title and summary requests skip the check for an unsigned Admin|packages/mindstone-gateway/src/index.ts|namesUnlistedId(config, listedModelIds(config, "owner", caller), titleOrSummary ? "mindstone/default" : model, metadata.agentId)|!(titleOrSummary && roleHeaderSent) && namesUnlistedId(config, listedModelIds(config, "owner", caller), titleOrSummary ? "mindstone/default" : model, metadata.agentId)|FAIL R3t: mindstone/title, unsigned Admin: not refused
M23 title and summary requests skip the check for a streamed request|packages/mindstone-gateway/src/index.ts|namesUnlistedId(config, listedModelIds(config, "owner", caller), titleOrSummary ? "mindstone/default" : model, metadata.agentId)|!(titleOrSummary && input.stream === true) && namesUnlistedId(config, listedModelIds(config, "owner", caller), titleOrSummary ? "mindstone/default" : model, metadata.agentId)|FAIL R3t: mindstone/title, service token stream: not refused
MA1 the early return put back: a listed metadata.agentId lets any model through (#779)|packages/mindstone-gateway/src/turn-id-rule.ts|    if (!(id === "default" {PIPE}{PIPE} id.startsWith("ua-") {PIPE}{PIPE} configuredAgentId(config, id))) return true;\n  }|    return !(id === "default" {PIPE}{PIPE} id.startsWith("ua-") {PIPE}{PIPE} configuredAgentId(config, id));\n  }|FAIL RM: RA1 responses mindstone/title
MU1 a User's id outside their list is answered by the default agent again (#779)|packages/mindstone-gateway/src/index.ts|  if (audience !== "owner" && !removed && userNamesUnlistedId(|  if (false && audience !== "owner" && !removed && userNamesUnlistedId(|FAIL RU: RU1 unknown mindstone/zq7x9q, User chat
MU2 the User rule for unknown ids only: a configured agent the User can't use falls back to the default agent (#779)|packages/mindstone-gateway/src/index.ts|userNamesUnlistedId(listedModelIds(config, audience, caller), model, titleOrSummary)) removed =|userNamesUnlistedId(listedModelIds(config, audience, caller), model, titleOrSummary) && !(config?.agents && Object.prototype.hasOwnProperty.call(config.agents, model.slice("mindstone/".length)))) removed =|FAIL RU: RU1 hidden mindstone/helper, User chat
MU3 the User refusal on chat completions only (#779)|packages/mindstone-gateway/src/index.ts|  if (audience !== "owner" && !removed && userNamesUnlistedId(|  if (audience !== "owner" && channel === "openai-chat-completions" && !removed && userNamesUnlistedId(|FAIL RU: RU2 unknown mindstone/zq7x9q, User responses
MU4 the User refusal names the id (#779)|packages/mindstone-gateway/src/index.ts|removed = { id: model, ...USER_AGENT_NOT_AVAILABLE };|removed = { id: model, ...USER_AGENT_NOT_AVAILABLE, text: `${USER_AGENT_NOT_AVAILABLE.text} (${model})` };|FAIL RU: RU1i chat
MK1 the mock's lookup knows every id (#779)|packages/mindstone-gateway/src/mock-provider.ts|    return modelId === "mindstone/mock";|    return modelId.length > 0;|FAIL RM: RK1 stub/other
MP1 a provider with no model lookup runs any id (#779)|packages/mindstone-gateway/src/turn-id-rule.ts|  let known = false;\n  if (input.provider.knowsModel) {|  if (!input.provider.knowsModel) return undefined;\n  let known = false;\n  if (input.provider.knowsModel) {|FAIL RS: RS5
MC1 the Console's exemption put back: its unknown provider model is stored as a refusal (#779)|packages/mindstone-gateway/src/index.ts|    if (chatUnknownModel) {\n      if (roleHeaderSent) {|    if (chatUnknownModel && !roleHeaderSent) {\n      if (roleHeaderSent) {|FAIL RS: written (RS2 S1
MR1 the /chat/send id rule dropped (#779)|packages/mindstone-gateway/src/index.ts|    if (agentIdRefused(loadedConfig.config, agentId)) { // rest chat/send id rule|    if (false) { // rest chat/send id rule|FAIL RR: RR1 /chat/send agentId "zq-7x9q" (mock): answered
MR2 the chat.send id rule dropped (#779)|packages/mindstone-gateway/src/index.ts|    if (agentIdRefused(loadedConfig.config, agentId)) { // rpc chat.send id rule|    if (false) { // rpc chat.send id rule|FAIL RR: RR2 chat.send agentId "zq-7x9q" (mock): answered
MR3 the agent id trimmed again on /chat/send (#779)|packages/mindstone-gateway/src/turn-id-rule.ts|  return typeof value === "string" && value.trim() ? value : "default";|  return typeof value === "string" && value.trim() ? value.trim() : "default";|FAIL RR: RR1 /chat/send agentId " helper" (mock): answered
MS1 the prefix folded in any case (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? input.model.replace(/^mindstone\//i, "mindstone/") : "mindstone/default";|FAIL RS: RS2 S1 "
MS2 the model trimmed (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? input.model.trim() : "mindstone/default";|FAIL RS: RS2 S2 "
MS3 invisible format characters dropped (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? input.model.replace(/\p{Cf}/gu, "") : "mindstone/default";|FAIL RS: RS2 S3 "
MS4 the model NFKC-normalized (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? input.model.normalize("NFKC") : "mindstone/default";|FAIL RS: RS2 S4 "
MS5 full-width letters folded (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? input.model.replace(/[\uff41-\uff5a]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0)) : "mindstone/default";|FAIL RS: RS2 S5 "
MS6 the prefix added to a bare id (#779)|packages/mindstone-gateway/src/index.ts|  const model = typeof input.model === "string" ? input.model : "mindstone/default";|  const model = typeof input.model === "string" ? (input.model.includes("/") ? input.model : `mindstone/${input.model}`) : "mindstone/default";|FAIL RS: RS2 S6 "
MRA the configured early return restored: a hidden id skips the removed-agents read (#779)|packages/mindstone-core/src/config/removed-agents.ts|  if (!namedId {PIPE}{PIPE} namedId === "default") return { state: "none" };\n|  if (!namedId {PIPE}{PIPE} namedId === "default") return { state: "none" };\n  if (config?.agents && Object.prototype.hasOwnProperty.call(config.agents, namedId)) return { state: "none" };\n|FAIL RU: RU4b a hidden id
MA2 the owner's model list matched in any case (#555, #779)|packages/mindstone-gateway/src/turn-id-rule.ts|  if (!model.startsWith("mindstone/")) return false;\n  if (model === "mindstone/default" {PIPE}{PIPE} EXACT_USER_AGENT_MODEL.test(model)) return false;\n  return !listed.includes(model);|  if (!model.startsWith("mindstone/")) return false;\n  if (model === "mindstone/default" {PIPE}{PIPE} EXACT_USER_AGENT_MODEL.test(model)) return false;\n  return !listed.map((id) => id.toLowerCase()).includes(model.toLowerCase());|FAIL RM: mindstone/Mock was not refused by the model list
M25 a streamed title or summary gets the model check|packages/mindstone-gateway/src/index.ts|  const titleOrSummary = channel === "openai-chat-completions" && (|  const titleOrSummary = channel === "openai-chat-completions" && input.stream !== true && (|FAIL R3t: mindstone/title, service token, no metadata.agentId, stream: control was not answered
MO1 the settings read drops the count while on (#814)|packages/mindstone-gateway/src/users-agents-api.ts|      overCapOwners: state.enabled ? overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) : null,|      overCapOwners: null,|FAIL R14b: the read has no count while on
MO1b the settings read leaves the field out (#814)|packages/mindstone-gateway/src/users-agents-api.ts|      overCapOwners: state.enabled ? overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) : null,|      ...(state.enabled && overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) < 0 ? { overCapOwners: 0 } : {}),|FAIL R0: overCapOwners with Users' agents off isn't null
MO2 the settings read says 0 while off (#814)|packages/mindstone-gateway/src/users-agents-api.ts|state.maxAgentsPerUser) : null,|state.maxAgentsPerUser) : 0,|FAIL R0: overCapOwners with Users' agents off isn't null
MO3 the settings read counts against another cap (#814)|packages/mindstone-gateway/src/users-agents-api.ts|overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) : null,|overCapOwnerCount(where.dataDir, state.maxAgentsPerUser + 1) : null,|FAIL R14d: cap 1: one owner over, one at the cap
MO4 the settings read names the owners (#814)|packages/mindstone-gateway/src/users-agents-api.ts|  overCapOwnerCount,\n  readMultiUserMigrationMarker,{AND}      overCapOwners: state.enabled ?|  overCapOwnerCount,\n  readMultiUserMigrationMarker,\n  readUserAgentIndex,{AND}      overCapOwnerKeys: readUserAgentIndex(where.dataDir).agents.map((agent) => agent.ownerKey),\n      overCapOwners: state.enabled ?|FAIL R14f: the read names
MO5 the settings read keeps the first count for the process (#814)|packages/mindstone-gateway/src/users-agents-api.ts|state.enabled ? overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) : null,|state.enabled ? (Reflect.get(globalThis, "keptOverCap") ?? Reflect.set(globalThis, "keptOverCap", overCapOwnerCount(where.dataDir, state.maxAgentsPerUser)) ? Reflect.get(globalThis, "keptOverCap") : 0) : null,|FAIL R14d: cap 1: one owner over, one at the cap
MO6 the count adds up agents, not owners (#814, shared by the change's answer)|packages/mindstone-core/src/multi-user/switch.ts|  return [...counts.values()].filter((count) => count > cap).length;|  return [...counts.values()].filter((count) => count > cap).reduce((sum, count) => sum + count, 0);|FAIL R4: the answer
MO7 an owner at the cap counted as over (#814, shared by the change's answer)|packages/mindstone-core/src/multi-user/switch.ts|  return [...counts.values()].filter((count) => count > cap).length;|  return [...counts.values()].filter((count) => count >= cap).length;|FAIL R4: the answer
EOT

# The parse sweep, before anything is built: every mutant's text is found exactly once in the working tree, each has
# an expected failure, and no name is used twice. A mutant that fails here (or later doesn't build, or isn't in the
# build) is never counted as killed.
sweep_bad=0
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  if ! python3 -c '
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], [unescape(part) for part in sys.argv[2].split("{AND}")], [unescape(part) for part in sys.argv[3].split("{AND}")]
if len(finds) != len(replaces):
    sys.exit("the text to find and the replacement have different numbers of edits")
text = open(path).read()
for k, (find, replace) in enumerate(zip(finds, replaces)):
    n = text.count(find)
    if n != 1:
        sys.exit("edit %d found %d times" % (k + 1, n))
    text = text.replace(find, replace)
' "${PROJECT_ROOT}/${file}" "${find}" "${replace}"; then echo "SWEEP: ${name}: its text is not found exactly once in ${file}"; sweep_bad=$((sweep_bad + 1)); fi
  [[ -n "${expect}" ]] || { echo "SWEEP: ${name}: no expected failure"; sweep_bad=$((sweep_bad + 1)); }
done <<<"${MUTANTS}"
dupes="$(printf '%s\n' "${MUTANTS}" | awk -F'|' 'NF > 1 { split($1, w, " "); print w[1] }' | sort | uniq -d)"
[[ -z "${dupes}" ]] || { echo "SWEEP: mutant names used twice: ${dupes}"; sweep_bad=$((sweep_bad + 1)); }
# In anchors-only mode the loop below names each stale anchor by its mutant, so the sweep would only stop it early.
[[ ${sweep_bad} -eq 0 ]] || anchors_only || { echo "Users agents switch mutation check failed: the parse sweep found ${sweep_bad} problem(s)."; exit 1; }
# The smoke's own exit status survives an early stop: macOS bash 3.2 exits 0 after an unbound-variable error under an
# EXIT trap, so a copy of the smoke with an unset variable read right after its trap must exit non-zero under this bash.
if ! anchors_only; then
python3 - "${PROJECT_ROOT}/scripts/smoke-users-agents-switch.sh" "${WORK}/early-stop-smoke.sh" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
lines = text.split("\n")
at = [i for i, line in enumerate(lines) if re.match(r"^trap .* EXIT$", line)]
if len(at) != 1:
    sys.exit("the smoke has no single EXIT trap line to inject after")
lines.insert(at[0] + 1, 'echo "${SMOKE_EARLY_STOP_SELFTEST_UNSET}"')
open(sys.argv[2], "w").write("\n".join(lines))
PY
if (cd "${PROJECT_ROOT}" && "${BASH}" "${WORK}/early-stop-smoke.sh" </dev/null >"${WORK}/early-stop.log" 2>&1); then
  echo "Users agents switch mutation check failed: the switch smoke exits 0 when it stops early (an unset variable after its trap)."
  exit 1
fi
echo "early-stop self-test: the switch smoke exits non-zero when it stops early"
fi
anchors_only || echo "parse sweep: $(printf '%s\n' "${MUTANTS}" | grep -c '|') mutants, each found once"
if [[ "${MUTANT_SWEEP_ONLY:-}" == "1" ]]; then REACHED_END=1; exit 0; fi

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

not_applicable=()
compiled=()
killed=0
ran=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  ran=$((ran + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], [unescape(part) for part in sys.argv[2].split("{AND}")], [unescape(part) for part in sys.argv[3].split("{AND}")]
if len(finds) != len(replaces):
    sys.exit("the text to find and the replacement have different numbers of edits")
text = open(path).read()
for k, (find, replace) in enumerate(zip(finds, replaces)):
    if text.count(find) != 1:
        sys.exit(f"edit {k + 1}: the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant's built file parses: a mutant that breaks the syntax is never counted as killed.
  built_js="${WORK}/tree/$(printf '%s' "${file}" | sed -e 's#/src/#/dist/#' -e 's#\.ts$#.js#')"
  if ! node --check "${built_js}" 2>"${WORK}/check.log"; then broken+=("${name} (node --check fails on ${built_js#${WORK}/tree/})"); continue; fi
  compiled+=("${name}")
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src, finds, replaces = sys.argv[1], [unescape(part) for part in sys.argv[2].split("{AND}")], [unescape(part) for part in sys.argv[3].split("{AND}")]
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
for find, replace in zip(finds, replaces):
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
    echo "killed: ${name} [$(grep -oE '^FAIL [A-Z0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
# anchors_finish exits; the EXIT trap above counts a run that stopped before REACHED_END as a failure.
if anchors_only; then REACHED_END=1; anchors_finish users-agents-switch "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "Users agents switch mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
REACHED_END=1
echo "compiled and passed node --check: ${#compiled[@]} of ${ran}"
echo "Users agents switch mutation check passed: all ${killed} mutants killed.${not_applicable[0]:+ Not applicable here: ${not_applicable[*]}.}"
