#!/usr/bin/env bash
# Mutation check for Users' agents at turn time (#391, second slice, part a): each refusal and check is turned off in a copy of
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
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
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

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill). A mutant of more
# than one edit in its file separates them with {ALSO}, in the text to find and in its replacement alike; each edit's
# text must be found exactly once.
#
# Not here, with reasons (each is defense in depth behind a check that is mutated here, and stays):
# - consoleTurnCaller's own owner check (it only decides the audience and the session key): with it skipped, every entry
#   point's turnAgentStore still refuses (C1 to C8 and E1 to E11 mutate those).
# - ownedUserAgents' "Users' agents off" fast path: tryPathsForAgent already refuses every User agent with them off.
# - the classification lock and the working note's ceiling log keyed with storeSessionKey: S5 mutates the key itself;
#   the two call sites are read in review (classification is off in this smoke).
# - reject's re-read after an interrupted delivery (store.get(approved.id)): it runs only after the filtered lookup
#   found a visible action, and an unfiltered prefix there resolves to that same action or to none, so the two
#   spellings answer alike (A2 and N11 mutate the filtered lookups).
# - allowNetwork for a User agent turn: it also needs the sandbox and the egress proxy, which this smoke doesn't run, so
#   opening it changes nothing here (persona and skill proposals: X4b, X4).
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
S1 no agent id in a User agent key|packages/mindstone-gateway/src/user-agents.ts|caller.userKey, agentId, conversationId|caller.userKey, conversationId|FAIL UA3: the key:
S2 user: session keys not kept|packages/mindstone-gateway/src/user-agents.ts|  return sessionKey.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return sessionKey === "never";|FAIL UA3: the user: prefix
S2b the user: prefix case-sensitive|packages/mindstone-gateway/src/user-agents.ts|  return sessionKey.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return sessionKey.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").startsWith(USER_AGENT_SESSION_PREFIX);|FAIL UA3: the user: prefix
S2c user: kept with Users' agents off|packages/mindstone-gateway/src/user-agents.ts|  if (!multiUserEnabled(config) {PIPE}{PIPE} typeof sessionKey !== "string") return false;|  if (typeof sessionKey !== "string") return false;|FAIL UA3: the user: prefix
S2n a look-alike user: prefix passes|packages/mindstone-gateway/src/user-agents.ts|  return sessionKey.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|  return sessionKey.trim().toLowerCase().startsWith(USER_AGENT_SESSION_PREFIX);|FAIL UA3: a look-alike user: prefix passed
S2d the Console takes a user: key|packages/mindstone-gateway/src/index.ts|  if (reservedSessionKey(config, metadata.sessionKey)) return|  if (false) return|FAIL GU3: a user: session key from chat completions metadata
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
S4 a User agent turn on the install's single session|packages/mindstone-gateway/src/index.ts|        sessionKey: conversationTurnKey(userAgentSessionKey(caller, agentId, forwarded.conversationId), classificationPolicyFor(config), owned.paths),|        sessionKey: gatewaySessionKey({ config, agentId, substrate: "openai", channel, chatType: "internal", senderId: caller.userId }),|FAIL GU1: the conversations are not each in their own session
S5 per-session state keyed by session key only|packages/mindstone-gateway/src/user-agents.ts|  return `${agentStoreKey(paths)}\u0000${sessionKey}`;|  return sessionKey;|FAIL UA3: two stores share a per-session state key
T1 web tools for a User agent turn|packages/mindstone-gateway/src/index.ts|      ...(capabilities?.web === false ? [] : webToolsForTurn({|      ...(false ? [] : webToolsForTurn({|FAIL GU4: a User agent turn was offered web_fetch
T2 MCP for a User agent turn|packages/mindstone-gateway/src/index.ts|  if (audience === "owner") return config?.routing?.pi?.noExtensions ? options :|  if (audience === "owner" {PIPE}{PIPE} audience === "agent_owner") return config?.routing?.pi?.noExtensions ? options :|FAIL UA4: a User agent turn runner
T3 the sandbox for a User agent turn|packages/mindstone-gateway/src/index.ts|  if (audience === "owner" && sandbox) {|  if ((audience === "owner" {PIPE}{PIPE} audience === "agent_owner") && sandbox) {|FAIL UA4: a User agent turn runner
T4 built-in tools for a User agent turn|packages/mindstone-gateway/src/index.ts|    builtinTools: toolsAllowed ? options.builtinTools : [],|    builtinTools: options.builtinTools,|FAIL GU4: a User agent turn was offered bash
T5 delegation for a User agent turn|packages/mindstone-gateway/src/index.ts|    const delegateAgents = delegateChild {PIPE}{PIPE} capabilities?.delegate === false ? [] :|    const delegateAgents = delegateChild ? [] :|FAIL GU4: a User agent turn was offered delegate
T6 tools and skills allowed for a User agent turn|packages/mindstone-gateway/src/index.ts|    const toolsAllowed = input.audience === "owner" {PIPE}{PIPE} input.toolsAllowed === true;|    const toolsAllowed = input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner" {PIPE}{PIPE} input.toolsAllowed === true;|FAIL GU4: a User agent turn was offered bash
T7 no memory tools for a User agent turn|packages/mindstone-gateway/src/memory-tools.ts|  if ((input.audience !== "owner" && input.audience !== "agent_owner") {PIPE}{PIPE} input.scope !== undefined) return [];|  if ((input.audience !== "owner" && (input.audience !== "agent_owner" {PIPE}{PIPE} process.env.NEVER_MUT !== "1")) {PIPE}{PIPE} input.scope !== undefined) return [];|FAIL UA4: a User agent turn has no memory tools
T7b the install documents in a User agent memory tools|packages/mindstone-gateway/src/memory-tools.ts|  const localDocuments = input.audience === "agent_owner" ? [] : memory?.localDocuments ?? [];|  const localDocuments = memory?.localDocuments ?? [];|FAIL UA4: a User agent turn read the install documents
T8 no todo tool for a User agent turn|packages/mindstone-gateway/src/todo-tool.ts|  if (turn.audience === "agent_owner") return true;|  if (false) return true;|FAIL UA4: a User agent turn has no todo tool
T9 a persona for a User agent turn|packages/mindstone-gateway/src/index.ts|capabilities ? {} : input.route?.personaId|false ? {} : input.route?.personaId|FAIL GU4: a User agent turn was given PERSONA-MARK
T10 the install invariants for a User agent turn|packages/mindstone-gateway/src/index.ts|documents: [...(capabilities ? [] : input.config?.memory?.localDocuments ?? []), ...fileMemoryDocuments]|documents: [...(input.config?.memory?.localDocuments ?? []), ...fileMemoryDocuments]|FAIL GU4: a User agent turn was given LOCALDOC-MARK
T10b the install documents in a User agent recall|packages/mindstone-gateway/src/index.ts|            localDocuments: capabilities ? undefined : input.config?.memory?.localDocuments,|            localDocuments: input.config?.memory?.localDocuments,|FAIL GU4: a User agent turn recalled the install documents
T11 KB recall reads the install folder for a User agent|packages/mindstone-core/src/knowledgebase/turn.ts|  if (!isUserAgentStore(paths)) {|  if (true) {|FAIL UA6: 
T11b the turn gives KB recall no store|packages/mindstone-gateway/src/index.ts|      paths: agentPaths,\n      audience: input.audience,\n      components: turnComponents,{ALSO}createKnowledgebaseRecallProvider(turnKnowledgebases, { paths: agentPaths, embedder }){ALSO}      ...kbSearchToolsForTurn({\n        config: input.config,\n        paths: agentPaths,|      paths: defaultAgentPaths(agentPaths),\n      audience: input.audience,\n      components: turnComponents,{ALSO}createKnowledgebaseRecallProvider(turnKnowledgebases, { paths: defaultAgentPaths(agentPaths), embedder }){ALSO}      ...kbSearchToolsForTurn({\n        config: input.config,\n        paths: defaultAgentPaths(agentPaths),|FAIL GU4: a User agent turn does not recall its own Documents
R1 the turn ignores Ranked Recall off|packages/mindstone-gateway/src/index.ts|enabled: capabilities ? capabilities.rankedRecall : |enabled: capabilities ? true : |FAIL GU1: Ranked Recall off (the record) still recalled
R1b capabilities ignore the record|packages/mindstone-gateway/src/user-agents.ts|rankedRecall: record?.rankedRecall === true,|rankedRecall: true,|FAIL UA4: Ranked Recall is not the record
R2 User turns recorded as not the owner|packages/mindstone-gateway/src/index.ts|      ownerTurn: audience === "owner" {PIPE}{PIPE} audience === "agent_owner",\n      ...(forwarded.userRole|      ownerTurn: audience === "owner",\n      ...(forwarded.userRole|FAIL GU1: control
R2b the owner chats left out of a User agent recall|packages/mindstone-gateway/src/index.ts|          excludeOwnerTranscripts: input.audience !== "owner" && input.audience !== "agent_owner",|          excludeOwnerTranscripts: input.audience !== "owner",|FAIL GU1: control: Ranked Recall did not find the fact
R3 a User agent identity read from the config|packages/mindstone-gateway/src/index.ts|agentRecord ? loadUserAgentIdentityContext(input.agentId, agentPaths, agentRecord) :|agentRecord && process.env.NEVER_MUT === "1" ? loadUserAgentIdentityContext(input.agentId, agentPaths, agentRecord) :|FAIL GU4: a User agent turn does not have its own IDENTITY.md
R3b USER.md dropped for a User agent owner|packages/mindstone-gateway/src/index.ts|  if (!context {PIPE}{PIPE} audience === "owner" {PIPE}{PIPE} audience === "agent_owner") return context;|  if (!context {PIPE}{PIPE} audience === "owner") return context;|FAIL GU4: a User agent turn does not have its own IDENTITY.md and USER.md
R4 identity files read through a link|packages/mindstone-core/src/identity/load.ts|constants.O_RDONLY {PIPE} constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK|constants.O_RDONLY {PIPE} constants.O_NONBLOCK|FAIL UA7: an identity file was read through a link
R5 IDENTITY.md and USER.md not checked as store entries|packages/mindstone-core/src/paths/agent.ts|  "IDENTITY.md", "USER.md",\n];|];|FAIL GU2: chat completions, User 1 naming an agent whose folder holds a link
R6 no MEMORY.md for a User agent owner|packages/mindstone-gateway/src/index.ts|          enabled: (input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && input.config?.memory?.index?.enabled !== false,|          enabled: input.audience === "owner" && input.config?.memory?.index?.enabled !== false,|FAIL GU4: a User agent turn does not have its own MEMORY.md index
R7 a User agent turn not learned from|packages/mindstone-gateway/src/memory-learning.ts|(input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && !input.scope|input.audience === "owner" && !input.scope|FAIL UA4: a User agent turn is not learned from
L1 chat completions runs a request naming another model|packages/mindstone-gateway/src/index.ts|    const chatModelRefusal = audience === "agent_owner" ? await|    const chatModelRefusal = audience === "agent_owner" && process.env.NEVER_MUT === "1" ? await|FAIL GU5: another model named
L1b responses runs a request naming another model|packages/mindstone-gateway/src/index.ts|    const responsesModelRefusal = audience === "agent_owner" ? await|    const responsesModelRefusal = audience === "agent_owner" && process.env.NEVER_MUT === "1" ? await|FAIL GU5: responses, another model named
L1c any model taken as the agent's|packages/mindstone-gateway/src/index.ts|  if (typeof requested === "string" && requested.trim() && requested !== locked && requested !== `mindstone/${agentId}`) return lockedModelRefusalText(locked);|  if (process.env.NEVER_MUT === "1") return lockedModelRefusalText(locked);|FAIL GU5: another model named
L2 the install default used for a User agent|packages/mindstone-gateway/src/index.ts|    id: lockedModel ?? resolveAgentModelId({ config, agentId, requested }),|    id: resolveAgentModelId({ config, agentId, requested }),|FAIL GU5: Atlas ran on chat
L3 a User agent with no model falls back to Pi|packages/mindstone-gateway/src/index.ts|  const fallback = config?.routing?.defaultModel;\n  return fallback && !isAgentModelAlias(fallback, config) ? fallback : undefined;|  return resolveAgentModelId({ config, agentId: record?.id ?? "default" });|FAIL UA10: no model to run on
L3b the turn runs with no model|packages/mindstone-gateway/src/index.ts|  if (capabilities && !lockedModel) return { routed: true, status: 409,|  if (false) return { routed: true, status: 409,|FAIL UA10: no model to run on
L3c the entry point asks the turn with no model|packages/mindstone-gateway/src/index.ts|  if (!locked) return NO_USER_AGENT_MODEL_TEXT;|  if (!locked) return undefined;|FAIL GU9: /v1/chat/completions
L6 a User agent's own alias refused as an unknown model|packages/mindstone-gateway/src/index.ts|  if (input.audience !== "owner" {PIPE}{PIPE} isAgentModelAlias(requested, input.config)) return undefined;|  if (isAgentModelAlias(requested, input.config)) return undefined;|FAIL GU14: expected the agent's answer
A1 User agent proposals listed to the Admin|packages/mindstone-gateway/src/index.ts|    const visible = store.list().filter((action) => approvalVisibleTo(action, undefined));|    const visible = store.list();|FAIL GU6: a User agent proposal is listed or counted for the Admin
A2 a User agent proposal shown to the Admin|packages/mindstone-gateway/src/index.ts|(entry) => approvalVisibleTo(entry, undefined));\n    if (!action) {|(entry) => true);\n    if (!action) {|FAIL GU6: the Admin can see a User agent proposal
A3 a User agent proposal approvable by anyone|packages/mindstone-core/src/channels/approval-actions.ts|  const action = store.get(id, (entry) => approvalVisibleTo(entry, options.ownerKey));|  const action = store.get(id);|FAIL UA5: deciding a User agent proposal
A3b a User agent proposal rejectable by anyone|packages/mindstone-core/src/channels/approval-actions.ts|  let action = store.get(id, (entry) => approvalVisibleTo(entry, options.ownerKey));|  let action = store.get(id);|FAIL UA5: rejecting a User agent proposal
A4 every proposal visible to everyone|packages/mindstone-core/src/channels/approval-actions.ts|  if (action.ownerKey === undefined) return ownerKey === undefined {PIPE}{PIPE} !ownerKey.startsWith("console:");\n  return ownerKey !== undefined && action.ownerKey === ownerKey;|  return true;|FAIL UA5: who may see a proposal
A5 a User agent turn proposes without its owner|packages/mindstone-gateway/src/index.ts|      ...(input.audience === "agent_owner" ? { ownerKey: consoleUserOwnerKey(agentOwnerOfTurn(input.metadata)?.userId ?? "") } : {}),|      ...({}),|FAIL GU6: a User agent proposal has no owner key
A5b proposals recorded without the owner key|packages/mindstone-core/src/channels/approval.ts|=> store.propose(params.ownerKey ? { ...action, ownerKey: params.ownerKey } : action),|=> store.propose(action),|FAIL UA5: a User agent turn proposal has no owner key
A6 a User agent turn proposes connector mutations|packages/mindstone-gateway/src/index.ts|      allowConnectorMutations: input.audience !== "agent_owner",|      allowConnectorMutations: true,|FAIL GU6: a User agent turn recorded a connector mutation
A6b the proposal discipline ignores allowConnectorMutations|packages/mindstone-core/src/channels/approval.ts|  const mutations = params.allowConnectorMutations === false ? [] : extracted.mutations;|  const mutations = extracted.mutations;|FAIL UA5: a connector mutation was proposed
A7 the CLI lists a User agent proposal|packages/mindstone-cli/src/index.ts|    const actions = (all ? store.list() : store.pending()).filter((entry) => approvalVisibleTo(entry, undefined));|    const actions = (all ? store.list() : store.pending());|FAIL UA5: the CLI lists a User agent proposal
A7b the CLI shows a User agent proposal|packages/mindstone-cli/src/index.ts|  const action = store.get(id, (entry) => approvalVisibleTo(entry, undefined));|  const action = store.get(id);|FAIL UA5: the CLI shows a User agent proposal
X1 the owner key compared in any case|packages/mindstone-gateway/src/user-agents.ts|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey === record.ownerKey;|  return record !== undefined && typeof caller.ownerKey === "string" && caller.ownerKey.toLowerCase() === record.ownerKey.toLowerCase();|FAIL UA2: an owner key in another case owns the agent
X4 skill proposals from a User agent turn|packages/mindstone-gateway/src/index.ts|    const allowSkill = input.audience === "owner";|    const allowSkill = input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner";|FAIL GU6: a User agent turn recorded a skill_install
X4b persona proposals from a User agent turn|packages/mindstone-gateway/src/index.ts|    const allowPersona = input.audience === "owner" && !input.scope;|    const allowPersona = (input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && !input.scope;|FAIL GU6: a User agent turn recorded a persona_create
X5 kb_search names the install knowledge bases for a User agent|packages/mindstone-gateway/src/kb-search-tool.ts|  const listed = knowledgebasesOf(offered.documents, offered);|  const listed = knowledgebasesOf(offered.documents, { ...offered, kbDirOf: () => turn.config?.knowledgebases?.dir });|FAIL UA6: kb_search names an install knowledge base
N5 a User agent turn gets skill lists|packages/mindstone-gateway/src/user-agents.ts|  return { skills: [], globalKnowledgebases: [], stepKnowledgebases: [] };|  return { skills: ["*"], globalKnowledgebases: [], stepKnowledgebases: [] };|FAIL UA4: a User agent turn components are not empty lists
N5b one turn's lists shared with the next|packages/mindstone-gateway/src/user-agents.ts|  return { skills: [], globalKnowledgebases: [], stepKnowledgebases: [] };\n}|  return SHARED_UA_TURN_LISTS;\n}\nconst SHARED_UA_TURN_LISTS = { skills: [], globalKnowledgebases: [], stepKnowledgebases: [] };|FAIL UA4: one turn's lists reach the next
N5c the turn ignores a User agent's lists|packages/mindstone-gateway/src/index.ts|const turnComponents = capabilities ? userAgentTurnComponents() : input.componentBounds|const turnComponents = capabilities && process.env.NEVER_MUT === "1" ? userAgentTurnComponents() : input.componentBounds|FAIL GU10: a User agent turn was offered an installed skill
N6 a User agent store runs another agent|packages/mindstone-gateway/src/index.ts|  if (isUserAgentStore(agentPaths) && agentPaths.agentId !== input.agentId) return|  if (false) return|FAIL UA10: a User agent store ran for another agent
N8 a model not written exactly falls back to default|packages/mindstone-gateway/src/index.ts|  if (multiUserEnabled(config) && looksLikeUserAgentModel(model)) return NOT_A_USER_AGENT_ID;|  if (false) return NOT_A_USER_AGENT_ID;|FAIL UA2: a model written
N8b model spellings not folded|packages/mindstone-gateway/src/index.ts|  const folded = model.normalize("NFKC").replace(/[\s\p{Cc}\p{Cf}]/gu, "").toLowerCase();|  const folded = model.trim().toLowerCase();|FAIL UA2: a model written
N8c two slashes not folded|packages/mindstone-gateway/src/index.ts|  return /^(mindstone\/+)?ua-/.test(folded);|  return /^(mindstone\/)?ua-/.test(folded);|FAIL UA2: a model written
N9 the no-conversation part a conversation id can spell|packages/mindstone-gateway/src/user-agents.ts|export const NO_CONVERSATION_PART = "%no-conversation";|export const NO_CONVERSATION_PART = "no-conversation";|FAIL UA3: the key with no conversation
N11 approval lookups match hidden proposals|packages/mindstone-core/src/channels/approval.ts|    const actions = visible ? this.#read().actions.filter(visible) : this.#read().actions;|    const actions = this.#read().actions;|FAIL UA5: deciding a User agent proposal
L4b the turn runs a model Pi doesn't know|packages/mindstone-gateway/src/index.ts|  if (capabilities && lockedModel && !(await userAgentModelAvailable(input.config, lockedModel))) return|  if (capabilities && lockedModel && process.env.NEVER_MUT === "1") return|FAIL GU11: a model Pi doesn't know, called directly
L5 a classification route skipped on a User agent's turn|packages/mindstone-gateway/src/index.ts|  if (classified?.outcome.outcome === "route") model = { ...model, id: classified.outcome.model };|  if (classified?.outcome.outcome === "route" && !capabilities) model = { ...model, id: classified.outcome.model };|FAIL GU12: gu12-card: want one call on other
L4 a model Pi doesn't know runs on another model|packages/mindstone-gateway/src/index.ts|  if (!(await userAgentModelAvailable(config, locked))) return unavailableUserAgentModelText(locked);|  if (process.env.NEVER_MUT === "1") return unavailableUserAgentModelText(locked);|FAIL GU5: a model Pi doesn't know
M1 /v1/models lists other owners' agents|packages/mindstone-gateway/src/index.ts|agents.filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|agents.filter((agent) => tryPathsForAgent(agent.id, { config }).ok)|FAIL UA9: control: other callers
M2 /v1/models lists an agent that can't be used|packages/mindstone-gateway/src/index.ts|agents.filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|agents.filter((agent) => callerOwns(caller, agent))|FAIL GU7: User 1 models
SI1 setup-incomplete above the ownership 404s|packages/mindstone-gateway/src/index.ts|  const agentPaths = store.paths;\n  // A User agent's store holds only|  const agentPaths = store.paths;\n  if (isSetupIncomplete(input.config)) return { routed: false, status: SETUP_INCOMPLETE_STATUS, body: undefined };\n  // A User agent's store holds only|FAIL GU13: another User's turn on that agent, called directly
SI2 the model-lock 409s above setup-incomplete|packages/mindstone-gateway/src/index.ts|  if (isSetupIncomplete(input.config)) return { routed: false, status: SETUP_INCOMPLETE_STATUS, body: undefined };\n  // What a User agent's turn may use (design §5.3); undefined for every other turn, which nothing below changes.\n  const agentRecord = isUserAgentStore(agentPaths) ? userAgentRecord(agentPaths.dataDir, input.agentId) : undefined;\n  const capabilities = capabilitiesForTurn(input.config, agentPaths, agentRecord);\n  const lockedModel = capabilities ? userAgentModel(input.config, agentRecord) : undefined;\n  if (capabilities && !lockedModel) return { routed: true, status: 409, body: { ok: false, error: NO_USER_AGENT_MODEL_TEXT, code: "no_model" } };\n  // The entry points check this before anything is stored; the turn checks it again for any caller that reaches it\n  // another way, since Pi would run a model id it doesn't know on another model.\n  if (capabilities && lockedModel && !(await userAgentModelAvailable(input.config, lockedModel))) return { routed: true, status: 409, body: { ok: false, error: unavailableUserAgentModelText(lockedModel), code: "model_unavailable" } };|  // What a User agent's turn may use (design §5.3); undefined for every other turn, which nothing below changes.\n  const agentRecord = isUserAgentStore(agentPaths) ? userAgentRecord(agentPaths.dataDir, input.agentId) : undefined;\n  const capabilities = capabilitiesForTurn(input.config, agentPaths, agentRecord);\n  const lockedModel = capabilities ? userAgentModel(input.config, agentRecord) : undefined;\n  if (capabilities && !lockedModel) return { routed: true, status: 409, body: { ok: false, error: NO_USER_AGENT_MODEL_TEXT, code: "no_model" } };\n  // The entry points check this before anything is stored; the turn checks it again for any caller that reaches it\n  // another way, since Pi would run a model id it doesn't know on another model.\n  if (capabilities && lockedModel && !(await userAgentModelAvailable(input.config, lockedModel))) return { routed: true, status: 409, body: { ok: false, error: unavailableUserAgentModelText(lockedModel), code: "model_unavailable" } };\n  if (isSetupIncomplete(input.config)) return { routed: false, status: SETUP_INCOMPLETE_STATUS, body: undefined };|FAIL GU13: an agent with no model on an unconfigured install
SI3 the entry-point model check above setup-incomplete|packages/mindstone-gateway/src/index.ts|  if (isSetupIncomplete(config)) return undefined;\n  const locked = userAgentModel(config, record);|  const locked = userAgentModel(config, record);|FAIL GU13: a no-model agent over HTTP on an unconfigured install
B1 briefs read a stored level for a User agent owner|packages/mindstone-gateway/src/index.ts|  return Boolean(conversationId) && ownedUserAgents(config, caller).length === 0;|  return Boolean(conversationId);|FAIL UA9: the owner of a User agent has a brief read at a stored level
I1 version 1 index not read|packages/mindstone-core/src/paths/agent.ts|= [1, 2];|= [2];|FAIL UA1: a version 1 entry
I2 a version 1 entry has Ranked Recall off|packages/mindstone-core/src/paths/agent.ts| : true,\n      ...(typeof entry.updatedAt| : false,\n      ...(typeof entry.updatedAt|FAIL UA1: a version 1 entry
I3 a version 2 model not checked|packages/mindstone-core/src/paths/agent.ts|      if (entry.model !== null && !isRecordModelId(entry.model)) return problems.push(|      if (false) return problems.push(|FAIL UA1: version 2 entries with no model
I4 a version 2 Ranked Recall not checked|packages/mindstone-core/src/paths/agent.ts|      if (typeof entry.rankedRecall !== "boolean") return problems.push(|      if (false) return problems.push(|FAIL UA1: version 2 entries with no model
EOT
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
path = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
# Several edits in one file are separated by {ALSO}, in the text to find and in its replacement alike.
finds, replaces = sys.argv[2].split("{ALSO}"), sys.argv[3].split("{ALSO}")
if len(finds) != len(replaces):
    sys.exit(f"{len(finds)} texts to find and {len(replaces)} replacements")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
for find, replace in zip(map(unescape, sys.argv[2].split("{ALSO}")), map(unescape, sys.argv[3].split("{ALSO}"))):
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
if anchors_only; then anchors_finish user-agents "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agents mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agents mutation check passed: all ${killed} mutants killed."
