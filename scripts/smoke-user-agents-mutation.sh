#!/usr/bin/env bash
# Mutation check for Users' agents at turn time (#391, MSA-2 part a): each refusal and check is turned off in a copy of
# the tree, the copy is built, and scripts/smoke-user-agents.sh must fail on the check named for that mutant (its first FAIL line must contain the
# mutant's expected text). A mutant that leaves the smoke green, or that fails some other check first, fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+120), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agents-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== User agents mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-user-agents.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^User agents smoke test passed.$" "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# Retired with MSA-2 (#391), with reasons:
# - "P3 the test switch not reported by the doctor" and "P6 the blanket refusal of User agents dropped": the test switch
#   and the blanket refusal are gone; the owner check replaces them (its mutants are in smoke-user-agents-mutation.sh;
#   "P6 the removed test switch's variable bypasses the owner check" and "P3 the unsigned identity warning dropped" here).
# - "M3 a connector reads its rotation from the default store": a connector can no longer run as a User agent (it owns
#   none), so its rotation is only ever read from the default store; G5 now checks the refusal ("G5 a connector runs a
#   listed User agent").
# - "S2-A delegation re-allowed for a User agent turn": the turn's capabilities are now the one gate; its mutant ("T5
#   delegation for a User agent turn") is killed in smoke-user-agents-mutation.sh, on a host whose settings would offer
#   delegation to a User agent.
# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
#
# Not here, with reasons (each is defense in depth behind a check that is mutated here, and stays):
# - consoleTurnCaller's own owner check (it only decides the audience and the session key): with it skipped, every entry
#   point's turnAgentStore still refuses (C1 to C8 and E1 to E11 mutate those).
# - ownedUserAgents' "Users' agents off" fast path: tryPathsForAgent already refuses every User agent with them off.
# - the classification lock and the working note's ceiling log keyed with storeSessionKey: S5 mutates the key itself;
#   the two call sites are read in review (classification is off in this smoke).
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
C1 the owner check dropped|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return record !== undefined;|FAIL UA2: the install got User 1
C2 owner compared by role|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return record !== undefined && caller.role === "user";|FAIL UA2: another User got User 1
C3 an Admin owns every User agent|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return record !== undefined && (caller.role === "admin" {PIPE}{PIPE} (typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey));|FAIL UA2: an Admin got User 1
C4 the install owns every User agent|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return record !== undefined && (caller.role === "install" {PIPE}{PIPE} (typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey));|FAIL UA2: the install got User 1
C5 the refusal body says why|packages/mindstone-gateway/src/index.ts|    if (!store.ok) { // openai chat completions\n      sendJson(res, 404, openAiError(AGENT_UNAVAILABLE_TEXT,|    if (!store.ok) { // openai chat completions\n      sendJson(res, 404, openAiError(AGENT_UNAVAILABLE_TEXT + store.error.code,|FAIL GU2: chat completions, User 2 naming Atlas
C6 a ua- model falls back to default|packages/mindstone-gateway/src/index.ts|  if (m && multiUserEnabled(config) && claimsUserAgent(m[1])) return m[1];|  if (m && process.env.NEVER_MUT === "1" && claimsUserAgent(m[1])) return m[1];|FAIL UA2: a User agent model fell back to default
C7 chat completions takes the owner from the record|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, caller.caller);\n    if (!store.ok) { // openai chat completions|turnAgentStore(agentId, loadedConfig.config, { ...caller.caller, ownerKey: userAgentRecord(runtimePathsFromEnv().dataDir, agentId)?.ownerKey });\n    if (!store.ok) { // openai chat completions|FAIL GU2: chat completions, User 2 naming Atlas
C8 responses takes the owner from the record|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, caller.caller);\n    if (!store.ok) { // openai responses|turnAgentStore(agentId, loadedConfig.config, { ...caller.caller, ownerKey: userAgentRecord(runtimePathsFromEnv().dataDir, agentId)?.ownerKey });\n    if (!store.ok) { // openai responses|FAIL GU2: responses, User 2 naming Atlas
E1 REST chat/send skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/send|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) { // rest chat/send|FAIL GU2: a refused request stored something
E2 REST chat/inject skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/inject|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) { // rest chat/inject|FAIL GU2: REST chat/inject for a listed User agent
E3 REST chat/abort skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/abort|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) { // rest chat/abort|FAIL GU2: REST chat/abort for a listed User agent
E4 REST chat/history skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/history|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) { // rest chat/history|FAIL GU2: REST chat/history for a listed User agent
E9 App Engine skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, config, INSTALL_CALLER);\n    if (!store.ok) { // app engine run|tryPathsForAgent(agentId, { config: config });\n    if (!store.ok) { // app engine run|FAIL GU2: 
E5 RPC chat.send skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.send|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.send|FAIL GU2: a refused request stored something
E6 RPC chat.inject skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.inject|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.inject|FAIL GU2: RPC chat.inject for a listed User agent
E7 RPC chat.abort skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.abort|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.abort|FAIL GU2: RPC chat.abort for a listed User agent
E8 RPC chat.history skips the owner check|packages/mindstone-gateway/src/index.ts|turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|tryPathsForAgent(agentId, { config: loadedConfig.config });\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|FAIL GU2: RPC chat.history for a listed User agent
E11 the turn resolves a missing store for an owner|packages/mindstone-gateway/src/index.ts|turnAgentStore(input.agentId, input.config, INSTALL_CALLER);|tryPathsForAgent(input.agentId, { config: input.config });|FAIL UA10: no store given
V1 the turn runs a User agent store for another audience|packages/mindstone-gateway/src/index.ts|  if (isUserAgentStore(agentPaths) !== (input.audience === "agent_owner")) return|  if (false) return|FAIL UA10: a User agent store as the owner audience
S1 no agent id in a User agent key|packages/mindstone-gateway/src/user-agents.ts|  return [USER_AGENT_SESSION_PREFIX.slice(0, -1), caller.userKey, agentId, conversationId|  return [USER_AGENT_SESSION_PREFIX.slice(0, -1), caller.userKey, conversationId|FAIL UA3: the key:
S2 user: session keys not kept|packages/mindstone-gateway/src/user-agents.ts|  return multiUserEnabled(config) && typeof sessionKey === "string" && sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return multiUserEnabled(config) && sessionKey === "never";|FAIL UA3: the user: prefix
S2b the user: prefix case-sensitive|packages/mindstone-gateway/src/user-agents.ts|  return multiUserEnabled(config) && typeof sessionKey === "string" && sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return multiUserEnabled(config) && typeof sessionKey === "string" && sessionKey.trim().startsWith(USER_AGENT_SESSION_PREFIX);|FAIL UA3: the user: prefix
S2c user: kept with Users' agents off|packages/mindstone-gateway/src/user-agents.ts|  return multiUserEnabled(config) && typeof sessionKey === "string" && sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return typeof sessionKey === "string" && sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|FAIL UA3: the user: prefix
S2d the Console takes a user: key|packages/mindstone-gateway/src/index.ts|  if (reservedSessionKey(config, metadata.sessionKey)) return|  if (false) return|FAIL GU3: a user: session key from the Admin metadata
S2e REST chat/send takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/send|    if (false && reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/send|FAIL GU3: a user: session key from REST chat/send
S2f REST chat/abort takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/abort|    if (false && reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/abort|FAIL GU3: a user: session key from REST chat/abort
S2g REST chat/inject takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/inject|    if (false && reservedSessionKey(loadedConfig.config, input.sessionKey)) {\n      sendJson(res, 400, { ok: false, error: RESERVED_SESSION_KEY_TEXT, code: RESERVED_SESSION_KEY_CODE });\n      return;\n    }\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) { // rest chat/inject|FAIL GU3: a user: session key from REST chat/inject
S2h REST chat/history takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, url.searchParams.get("sessionKey"))) {|    if (false && reservedSessionKey(loadedConfig.config, url.searchParams.get("sessionKey"))) {|FAIL GU3: a user: session key from REST chat/history
S2i App Engine takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(config, input.sessionKey)) {|    if (false && reservedSessionKey(config, input.sessionKey)) {|FAIL GU3: a user: session key from App Engine
S2j RPC chat.send takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.send|    if (false && reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.send|FAIL GU3: a user: session key from RPC chat.send
S2k RPC chat.history takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|    if (false && reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.history|FAIL GU3: a user: session key from RPC chat.history
S2l RPC chat.inject takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.inject|    if (false && reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.inject|FAIL GU3: a user: session key from RPC chat.inject
S2m RPC chat.abort takes a user: key|packages/mindstone-gateway/src/index.ts|    if (reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.abort|    if (false && reservedSessionKey(loadedConfig.config, params.sessionKey)) return { status: 400, body: rpcError(id, RESERVED_SESSION_KEY_CODE, RESERVED_SESSION_KEY_TEXT) };\n    const store = turnAgentStore(agentId, loadedConfig.config, INSTALL_CALLER);\n    if (!store.ok) return { status: 404, body: rpcError(id, AGENT_UNAVAILABLE_CODE, AGENT_UNAVAILABLE_TEXT) }; // rpc chat.abort|FAIL GU3: a user: session key from RPC chat.abort
S3 abort by run id across stores|packages/mindstone-gateway/src/index.ts|[byId && byId.storeKey !== storeKey ?|[byId && byId.storeKey === "never-a-store" ?|FAIL UA8: a run in a User agent store was stopped by id
S3b abort by session across stores|packages/mindstone-gateway/src/run-manager.ts|(storeKey === undefined {PIPE}{PIPE} run.storeKey === storeKey)|true|FAIL UA8: a run in a User agent store was stopped by session
S3c a run recorded without its store|packages/mindstone-gateway/src/index.ts|    storeKey: agentStoreKey(agentPaths),\n    metadata: { provider: provider.id, model: model.id },|    metadata: { provider: provider.id, model: model.id },|FAIL UA10: a User agent run is recorded in store
S4 a User agent turn on the install's single session|packages/mindstone-gateway/src/index.ts|        sessionKey: userAgentSessionKey(caller, agentId, forwarded.conversationId),|        sessionKey: gatewaySessionKey({ config, agentId, substrate: "openai", channel, chatType: "internal", senderId: caller.userId }),|FAIL GU1: the conversations are not each in their own session
S5 per-session state keyed by session key only|packages/mindstone-gateway/src/user-agents.ts|  return `${agentStoreKey(paths)}\u0000${sessionKey}`;|  return sessionKey;|FAIL UA3: two stores share a per-session state key
T1 web tools for a User agent turn|packages/mindstone-gateway/src/index.ts|      ...(capabilities?.web === false ? [] : webToolsForTurn({|      ...(false ? [] : webToolsForTurn({|FAIL GU4: a User agent turn was offered web_fetch
T2 MCP for a User agent turn|packages/mindstone-gateway/src/index.ts|  if (audience === "owner") return config?.routing?.pi?.noExtensions ? options :|  if (audience === "owner" {PIPE}{PIPE} audience === "agent_owner") return config?.routing?.pi?.noExtensions ? options :|FAIL UA4: a User agent turn runner
T3 the sandbox for a User agent turn|packages/mindstone-gateway/src/index.ts|  if (audience === "owner" && sandbox) {|  if ((audience === "owner" {PIPE}{PIPE} audience === "agent_owner") && sandbox) {|FAIL UA4: a User agent turn runner
T4 built-in tools for a User agent turn|packages/mindstone-gateway/src/index.ts|    builtinTools: toolsAllowed ? options.builtinTools : [],|    builtinTools: options.builtinTools,|FAIL GU4: a User agent turn was offered bash
T5 delegation for a User agent turn|packages/mindstone-gateway/src/index.ts|    const delegateAgents = delegateChild {PIPE}{PIPE} capabilities?.delegate === false ? [] :|    const delegateAgents = delegateChild ? [] :|FAIL GU4: a User agent turn was offered delegate
T6 tools and skills allowed for a User agent turn|packages/mindstone-gateway/src/index.ts|    const toolsAllowed = input.audience === "owner" {PIPE}{PIPE} input.toolsAllowed === true;|    const toolsAllowed = input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner" {PIPE}{PIPE} input.toolsAllowed === true;|FAIL GU4: a User agent turn was offered skill_load
T7 no memory tools for a User agent turn|packages/mindstone-gateway/src/memory-tools.ts|  if ((input.audience !== "owner" && input.audience !== "agent_owner") {PIPE}{PIPE} input.scope !== undefined) return [];|  if ((input.audience !== "owner" && (input.audience !== "agent_owner" {PIPE}{PIPE} process.env.NEVER_MUT !== "1")) {PIPE}{PIPE} input.scope !== undefined) return [];|FAIL UA4: a User agent turn has no memory tools
T7b the install documents in a User agent memory tools|packages/mindstone-gateway/src/memory-tools.ts|  const localDocuments = input.audience === "agent_owner" ? [] : memory?.localDocuments ?? [];|  const localDocuments = memory?.localDocuments ?? [];|FAIL UA4: a User agent turn read the install documents
T8 no todo tool for a User agent turn|packages/mindstone-gateway/src/todo-tool.ts|  if (turn.audience === "agent_owner") return true;|  if (false) return true;|FAIL UA4: a User agent turn has no todo tool
T9 a persona for a User agent turn|packages/mindstone-gateway/src/index.ts|capabilities ? {} : input.route?.personaId|false ? {} : input.route?.personaId|FAIL GU4: a User agent turn was given PERSONA-MARK
T10 the install invariants for a User agent turn|packages/mindstone-gateway/src/index.ts|documents: [...(capabilities ? [] : input.config?.memory?.localDocuments ?? []), ...fileMemoryDocuments]|documents: [...(input.config?.memory?.localDocuments ?? []), ...fileMemoryDocuments]|FAIL GU4: a User agent turn was given LOCALDOC-MARK
T10b the install documents in a User agent recall|packages/mindstone-gateway/src/index.ts|            localDocuments: capabilities ? undefined : input.config?.memory?.localDocuments,|            localDocuments: input.config?.memory?.localDocuments,|FAIL GU4: a User agent turn recalled the install documents
T11 KB recall reads the install folder for a User agent|packages/mindstone-core/src/knowledgebase/load.ts|  if (isUserAgentStore(options.paths)) {|  if (false) {|FAIL UA6: 
T11b the turn gives KB recall no store|packages/mindstone-gateway/src/index.ts|              ...(capabilities ? { paths: agentPaths } : {}),|              ...({}),|FAIL GU4: a User agent turn recalled the install knowledge base
R1 the turn ignores Ranked Recall off|packages/mindstone-gateway/src/index.ts|enabled: capabilities ? capabilities.rankedRecall : |enabled: capabilities ? true : |FAIL GU1: Ranked Recall off (the record) still recalled
R1b capabilities ignore the record|packages/mindstone-gateway/src/user-agents.ts|    rankedRecall: record?.rankedRecall === true,|    rankedRecall: true,|FAIL UA4: Ranked Recall is not the record
R2 User turns recorded as not the owner|packages/mindstone-gateway/src/index.ts|      ownerTurn: audience === "owner" {PIPE}{PIPE} audience === "agent_owner",\n      ...(forwarded.userRole|      ownerTurn: audience === "owner",\n      ...(forwarded.userRole|FAIL GU1: control
R2b the owner chats left out of a User agent recall|packages/mindstone-gateway/src/index.ts|          excludeOwnerTranscripts: input.audience !== "owner" && input.audience !== "agent_owner",|          excludeOwnerTranscripts: input.audience !== "owner",|FAIL GU1: control: Ranked Recall did not find the fact
R3 a User agent identity read from the config|packages/mindstone-gateway/src/index.ts|agentRecord ? loadUserAgentIdentityContext(input.agentId, agentPaths, agentRecord) :|agentRecord && process.env.NEVER_MUT === "1" ? loadUserAgentIdentityContext(input.agentId, agentPaths, agentRecord) :|FAIL GU4: a User agent turn does not have its own IDENTITY.md
R3b USER.md dropped for a User agent owner|packages/mindstone-gateway/src/index.ts|  if (!context {PIPE}{PIPE} audience === "owner" {PIPE}{PIPE} audience === "agent_owner") return context;|  if (!context {PIPE}{PIPE} audience === "owner") return context;|FAIL GU4: a User agent turn does not have its own IDENTITY.md and USER.md
R4 identity files read through a link|packages/mindstone-core/src/identity/load.ts|constants.O_RDONLY {PIPE} constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK|constants.O_RDONLY {PIPE} constants.O_NONBLOCK|FAIL UA7: an identity file was read through a link
R5 IDENTITY.md and USER.md not checked as store entries|packages/mindstone-core/src/paths/agent.ts|  "IDENTITY.md", "USER.md",\n];|];|FAIL GU2: chat completions, User 1 naming an agent whose folder holds a link
R6 no MEMORY.md for a User agent owner|packages/mindstone-gateway/src/index.ts|          enabled: (input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && input.config?.memory?.index?.enabled !== false,|          enabled: input.audience === "owner" && input.config?.memory?.index?.enabled !== false,|FAIL GU4: a User agent turn does not have its own MEMORY.md index
R7 a User agent turn not learned from|packages/mindstone-gateway/src/memory-learning.ts|(input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && !input.scope|input.audience === "owner" && !input.scope|FAIL UA4: a User agent turn is not learned from
L1 chat completions runs a request naming another model|packages/mindstone-gateway/src/index.ts|    const chatModelRefusal = audience === "agent_owner" ?|    const chatModelRefusal = audience === "agent_owner" && process.env.NEVER_MUT === "1" ?|FAIL GU5: another model named
L1b responses runs a request naming another model|packages/mindstone-gateway/src/index.ts|    const responsesModelRefusal = audience === "agent_owner" ?|    const responsesModelRefusal = audience === "agent_owner" && process.env.NEVER_MUT === "1" ?|FAIL GU5: responses, another model named
L1c any model taken as the agent's|packages/mindstone-gateway/src/index.ts|  if (requested === locked {PIPE}{PIPE} requested === `mindstone/${agentId}`) return undefined;|  if (requested === requested) return undefined;|FAIL GU5: another model named
L2 the install default used for a User agent|packages/mindstone-gateway/src/index.ts|    id: lockedModel ?? resolveAgentModelId({ config, agentId, requested }),|    id: resolveAgentModelId({ config, agentId, requested }),|FAIL GU5: Atlas ran on chat
L3 a User agent with no model falls back to Pi|packages/mindstone-gateway/src/index.ts|  const fallback = config?.routing?.defaultModel;\n  return fallback && !isAgentModelAlias(fallback, config) ? fallback : undefined;|  return resolveAgentModelId({ config, agentId: record?.id ?? "default" });|FAIL UA10: no model to run on
L3b the turn runs with no model|packages/mindstone-gateway/src/index.ts|  if (capabilities && !lockedModel) return { routed: true, status: 409,|  if (false) return { routed: true, status: 409,|FAIL UA10: no model to run on
L3c the entry point asks the turn with no model|packages/mindstone-gateway/src/index.ts|  if (!locked) return NO_USER_AGENT_MODEL_TEXT;|  if (!locked) return undefined;|FAIL GU9: /v1/chat/completions
A1 User agent proposals listed to the Admin|packages/mindstone-gateway/src/index.ts|    const visible = store.list().filter((action) => approvalVisibleTo(action, undefined));|    const visible = store.list();|FAIL GU6: a User agent proposal is listed or counted for the Admin
A2 a User agent proposal shown to the Admin|packages/mindstone-gateway/src/index.ts|    if (!action {PIPE}{PIPE} !approvalVisibleTo(action, undefined)) {|    if (!action) {|FAIL GU6: the Admin can see a User agent proposal
A3 a User agent proposal approvable by anyone|packages/mindstone-core/src/channels/approval-actions.ts|  if (!action {PIPE}{PIPE} !approvalVisibleTo(action, options.ownerKey)) throw new ApprovalActionError(`no proposed action matches id "${id}"`, "not_found", 404);\n  const repair|  if (!action) throw new ApprovalActionError(`no proposed action matches id "${id}"`, "not_found", 404);\n  const repair|FAIL UA5: deciding a User agent proposal
A3b a User agent proposal rejectable by anyone|packages/mindstone-core/src/channels/approval-actions.ts|  if (!action {PIPE}{PIPE} !approvalVisibleTo(action, options.ownerKey)) throw new ApprovalActionError(`no proposed action matches id "${id}"`, "not_found", 404);\n  // An approve that was|  if (!action) throw new ApprovalActionError(`no proposed action matches id "${id}"`, "not_found", 404);\n  // An approve that was|FAIL UA5: rejecting a User agent proposal
A4 every proposal visible to everyone|packages/mindstone-core/src/channels/approval-actions.ts|  return action.ownerKey === undefined {PIPE}{PIPE} (ownerKey !== undefined && action.ownerKey === ownerKey);|  return true;|FAIL UA5: who may see a proposal
A5 a User agent turn proposes without its owner|packages/mindstone-gateway/src/index.ts|      ...(input.audience === "agent_owner" ? { ownerKey: consoleUserOwnerKey(agentOwnerOfTurn(input.metadata)?.userId ?? "") } : {}),|      ...({}),|FAIL GU6: a User agent proposal has no owner key
A5b proposals recorded without the owner key|packages/mindstone-core/src/channels/approval.ts|=> store.propose(params.ownerKey ? { ...action, ownerKey: params.ownerKey } : action),|=> store.propose(action),|FAIL UA5: a User agent turn proposal has no owner key
A6 a User agent turn proposes connector mutations|packages/mindstone-gateway/src/index.ts|      allowConnectorMutations: input.audience !== "agent_owner",|      allowConnectorMutations: true,|FAIL GU6: a User agent turn recorded a connector mutation
A6b the proposal discipline ignores allowConnectorMutations|packages/mindstone-core/src/channels/approval.ts|  const mutations = params.allowConnectorMutations === false ? [] : extracted.mutations;|  const mutations = extracted.mutations;|FAIL UA5: a connector mutation was proposed
A7 the CLI lists a User agent proposal|packages/mindstone-cli/src/index.ts|    const actions = (all ? store.list() : store.pending()).filter((entry) => approvalVisibleTo(entry, undefined));|    const actions = (all ? store.list() : store.pending());|FAIL UA5: the CLI lists a User agent proposal
A7b the CLI shows a User agent proposal|packages/mindstone-cli/src/index.ts|  if (!action {PIPE}{PIPE} !approvalVisibleTo(action, undefined)) throw new Error(|  if (!action) throw new Error(|FAIL UA5: the CLI shows a User agent proposal
M1 /v1/models lists other owners' agents|packages/mindstone-gateway/src/index.ts|agents.filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|agents.filter((agent) => tryPathsForAgent(agent.id, { config }).ok)|FAIL UA9: control: other callers
M2 /v1/models lists an agent that can't be used|packages/mindstone-gateway/src/index.ts|agents.filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|agents.filter((agent) => callerOwns(caller, agent))|FAIL GU7: User 1 models
B1 briefs read a stored level for a User agent owner|packages/mindstone-gateway/src/index.ts|  return Boolean(conversationId) && ownedUserAgents(config, caller).length === 0;|  return Boolean(conversationId);|FAIL UA9: the owner of a User agent has a brief read at a stored level
I1 version 1 index not read|packages/mindstone-core/src/paths/agent.ts|= [1, 2];|= [2];|FAIL UA1: a version 1 entry
I2 a version 1 entry has Ranked Recall off|packages/mindstone-core/src/paths/agent.ts| : true,\n      ...(typeof entry.updatedAt| : false,\n      ...(typeof entry.updatedAt|FAIL UA1: a version 1 entry
I3 a version 2 model not checked|packages/mindstone-core/src/paths/agent.ts|      if (typeof entry.model !== "string" {PIPE}{PIPE} entry.model.length > 200 {PIPE}{PIPE} !RECORD_MODEL_ID.test(entry.model)) return problems.push(|      if (false) return problems.push(|FAIL UA1: version 2 entries with no model
I4 a version 2 Ranked Recall not checked|packages/mindstone-core/src/paths/agent.ts|      if (typeof entry.rankedRecall !== "boolean") return problems.push(|      if (false) return problems.push(|FAIL UA1: version 2 entries with no model
EOT
killed=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then broken+=("${name} (text not found once)"); continue; fi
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
    echo "killed: ${name} [$(grep -oE '^FAIL (UA|GU)[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agents mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agents mutation check passed: all ${killed} mutants killed."
