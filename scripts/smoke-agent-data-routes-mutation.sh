#!/usr/bin/env bash
# Mutation check for an agent's own data outside the turn (#531, slices 1 and 2; the working note's edits, #782; its frame
# markers in the turn's prompt, #797): each guarantee is turned off in a copy of
# the tree, the copy is built, and scripts/smoke-agent-data-routes.sh must fail on the check named for that mutant (its
# first FAIL line must contain the mutant's expected text). A mutant that leaves the smoke green, or that fails some
# other check first, fails this check. Every mutant must build, and every built file it touches must pass
# `node --check`: a mutant that doesn't compile is a failure of this check, never a kill. The working tree is never
# changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port (base+152),
# one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-data-routes-mutation.XXXXXX")"
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap (and $? reads 0 inside it), so a run that didn't reach its end is a failure here unless it exited non-zero itself.
trap 'status=$?; rm -rf "${WORK}"; if [[ "${status}" -eq 0 && "${REACHED_END:-}" != "1" ]]; then echo "Agent data routes mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent data routes mutation check =="

if ! anchors_only; then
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
fi

# A source file's built file: packages/<p>/src/<f>.ts -> packages/<p>/dist/<f>.js.
built_of() { printf '%s' "$1" | sed -e 's#/src/#/dist/#' -e 's#\.ts$#.js#'; }
# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-data-routes.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Agent data routes smoke test passed.$" "${WORK}/smoke.log"
}

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {NEWFILE} makes a file that must not
# exist yet) | replacement | the FAIL text that must kill it (the smoke's first failure must contain it: a failure of
# some other check is not a kill). A mutant with more than one edit in its file separates them with {AND} in both the
# text to find and the replacement; each edit's text is found exactly once in the file as the edits before it left it.
#
# Not here, with reasons (each is defense in depth behind a check that is mutated here, or in another suite, and stays):
# - callerOwns and turnAgentStore's own owner check: the sink calls them, never a copy; they are mutated in
#   smoke-user-agents-mutation.sh (C1 to C4) and smoke-user-agents-routes-mutation.sh (W1). O1 to O6 drop the owner
#   check for one route each, at the sink's call.
# - tryPathsForAgent's id pattern and folder confinement: mutated in smoke-agent-paths-mutation.sh. The sink's own id
#   format check comes first; turnAgentStore refuses every id it refuses, with the same 404, so no answer shows it.
#   FMT pins its answer for the ids it lists (refused and accepted; FM1, FM2), and the guard's order check pins its
#   place before the lookup (F1).
# - the identity check before the routes (identity-signature.ts): mutated in smoke-signed-identity-mutation.sh. The
#   mount's own signature check behind it is I1, killed by IB, which calls the routes with an unsigned identity
#   recorded as if that check had let it through.
# - the sink's admin surface refusing a User agent's store: the admin routes pass the default id, which never resolves
#   to one, so the refusal can't be reached from a route; D0 and the admin rows of P and W check those routes read the
#   default store only.
# - the hold on the store by the plan DELETE, the undo, the settings write and the working note's replace (#782): a
#   removal only waits for it; the race is the removal's (store-work.ts), and holdStoreFor's own check is covered by the
#   user agents routes suite (GR6). The working note's clear is H2, in process (RC), with the agent marked removed after
#   the owner check: over HTTP no removal can land there, since the clear runs from the sink to its write without a wait.
# - the memory bodies' own checks (the learned id, the limit and before, the settings body, the owner rule in the default
#   store): the admin routes' checks, unchanged, and mutated in smoke-experiential-weighting-mutation.sh.
# - the 404 after a refused hold: reached only when the agent is marked removed between the sink and the write (H2
#   covers the working note's clear in process).
# - a clear never lowers the conversation's classification level (WC): the clear makes no classification call to drop.
# - the conversation id's checks (one line, at most 256 characters): the same checks as the admin plan route; the id
#   only names a file through a hash (core tools/todo.ts, memory/working-note.ts).
# - a cap measure that skips the frame fold (#797): the fold keeps every text's length, so the mutant is equivalent and
#   can't be killed. RE1 removes the fold from the one render both cap measures and the prompt use.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
O5 the working note checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "working-note" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL W: User two reading ua-a1's working note (c1) reached it
O6 the plan checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "plan" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL P: User two reading ua-a1's plan (c1) reached it
O7 the classification reset checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "classification-reset" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL X: User one: POST on another User's agent
A1 the reset is under the mount's own signature check|packages/mindstone-gateway/src/user-api.ts|  if (dataRoute && !deps.signedRequest(req)) {|  if (dataRoute && dataRoute.name !== "classification-reset" && !deps.signedRequest(req)) {|FAIL IB: an unsigned identity past the identity check, POST /user/agents/ua-a1/classification/reset
A2 the install caller gets user_required on the reset|packages/mindstone-gateway/src/user-api.ts|  if (!caller.ownerKey) return deps.sendJson(res, 400,|  if (!caller.ownerKey) return dataRoute?.name === "classification-reset" ? deps.sendJson(res, 404, deps.agentUnavailableBody) : deps.sendJson(res, 400,|FAIL I: the service token naming no user, POST /user/agents/ua-a1/classification/reset
D1 the sink resolves the agent's store, not the default|packages/mindstone-gateway/src/index.ts|  const store = Object.freeze({ paths: resolved.paths,|  const store = Object.freeze({ paths: user ? defaultAgentPaths() : resolved.paths,|FAIL P: User one reading their own agent's plan
D3 the plan and note read their store|packages/mindstone-gateway/src/agent-data-routes.ts|    const plan = todoForConsole(input.config, sessionKey, store.paths);{AND}    if (!clearTodo(sessionKey, store.paths)) return{AND}    peek = peekWorkingNote(sessionKey, store.paths);|    const plan = todoForConsole(input.config, sessionKey, undefined);{AND}    if (!clearTodo(sessionKey, undefined)) return{AND}    peek = peekWorkingNote(sessionKey, undefined);|FAIL P: User one reading their own agent's plan
MA1 the owner's memory writes are audited with their agent|packages/mindstone-gateway/src/user-api.ts|    if (answer.audit) audit({ ...answer.audit, agentId: dataRoute.agentId });|    if (answer.audit) audit({ ...answer.audit });|FAIL M: the owner's memory writes weren't audited
X1d an owner route never falls back to the default store's memories|packages/mindstone-gateway/src/agent-data-routes.ts|  const memory = resolveWeightableMemories([id], { config: input.config, paths: store.paths }).get(id);|  const memory = resolveWeightableMemories([id], { config: input.config, paths: store.paths }).get(id) ?? (store.store === "user" && id.startsWith("learned:") ? resolveWeightableMemories([id], { config: input.config }).get(id) : undefined);|FAIL M: User one naming the default store's
N1 doesn't exist, never forbidden|packages/mindstone-gateway/src/user-api.ts|    if (!data.ok) return notFound(dataRoute.agentId);|    if (!data.ok) return readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === dataRoute.agentId) ? refuse(403, { error: "forbidden", code: "forbidden" }, dataRoute.agentId) : notFound(dataRoute.agentId);|FAIL X: User one: GET on another User's agent
N2 the refusal never says why|packages/mindstone-gateway/src/user-api.ts|    if (!data.ok) return notFound(dataRoute.agentId);|    if (!data.ok) { const why = deps.agentStore(dataRoute.agentId, config, caller); return deps.sendJson(res, 404, { ...Object(deps.agentUnavailableBody), reason: why.ok ? "ok" : String((why.error as { code?: unknown }).code) }); }|FAIL X: User one: GET on another User's agent
N3 a real agent and an unknown one get the same headers|packages/mindstone-gateway/src/user-api.ts|    if (!data.ok) return notFound(dataRoute.agentId);|    if (!data.ok) { if (readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === dataRoute.agentId)) res.setHeader("x-mindstone-agent-listed", "1"); return notFound(dataRoute.agentId); }|the headers differ from another User's agent's
SK1 the owner routes never take a session key|packages/mindstone-gateway/src/user-api.ts|    return workingNoteAnswer(store, store.sessionKeyFor(conversationId), deps.workingNoteSettings(config), deps.classification(config));|    return workingNoteAnswer(store, new URL(req.url ?? "/", "http://localhost").searchParams.get("sessionKey") ?? store.sessionKeyFor(conversationId), deps.workingNoteSettings(config), deps.classification(config));|FAIL W: a sessionKey query on the owner route was used
I1 the mount refuses an unsigned identity itself (the backstop)|packages/mindstone-gateway/src/user-api.ts|  if (dataRoute && !deps.signedRequest(req)) {|  if (dataRoute && !deps.signedRequest(req) && process.env.NEVER_MUT === "1") {|FAIL IB: an unsigned identity past the identity check
I2 the install caller gets user_required on the data routes|packages/mindstone-gateway/src/user-api.ts|  const caller = deps.callerOf(req);\n  if (!caller.ownerKey) return|  if (dataRoute && !deps.signedRequest(req)) return deps.sendJson(res, 401, { ok: false, error: "unsigned", code: "identity_signature_required" });\n  const caller = deps.callerOf(req);\n  if (!caller.ownerKey) return|FAIL I: the service token naming no user
N4 the Admin's refusal doesn't differ for a real agent|packages/mindstone-gateway/src/user-api.ts|    if (!data.ok) return notFound(dataRoute.agentId);|    if (!data.ok) { if (caller.role === "admin" && dataRoute.name === "working-note" && readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === dataRoute.agentId)) res.setHeader("x-mindstone-agent-listed", "1"); return notFound(dataRoute.agentId); }|FAIL X: the Admin: GET /user/agents/ua-nope1/conversations/c1/working-note: the headers differ
N5 User two's refusal doesn't differ for a real agent|packages/mindstone-gateway/src/user-api.ts|    if (!data.ok) return notFound(dataRoute.agentId);|    if (!data.ok) { if (caller.ownerKey === "console:user-two" && req.method === "DELETE" && readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === dataRoute.agentId)) res.setHeader("x-mindstone-agent-listed", "1"); return notFound(dataRoute.agentId); }|FAIL X: User two: DELETE /user/agents/ua-nope1/conversations/c1/plan: the headers differ
F1 the id's format is checked before any lookup|packages/mindstone-gateway/src/index.ts|  if (input.surface === "owner" && !routeUserAgentIdOk(input.agentId)) return { ok: false };\n|  void routeUserAgentIdOk;\n|FAIL S: agentDataStore doesn't check the owner surface's id format before its lookup
FM1 the id format refuses what isn't a User agent id|packages/mindstone-gateway/src/index.ts|const ROUTE_USER_AGENT_ID = /^ua-[a-z0-9]{1,61}$/;|const ROUTE_USER_AGENT_ID = /[\s\S]*/;|FAIL FMT: the format check accepts
FM2 the id format has a length cap|packages/mindstone-gateway/src/index.ts|const ROUTE_USER_AGENT_ID = /^ua-[a-z0-9]{1,61}$/;|const ROUTE_USER_AGENT_ID = /^ua-[a-z0-9]+$/;|FAIL FMT: the format check accepts "ua-aaaa
O1 the learned list checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "memory-learned" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL M: User two listing ua-a1's learned memories reached them
O2 undo checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "memory-learned-undo" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL M: User two undoing ua-a1's learned memory reached it
O3 weights check the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "memory-weights" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL M: User two reading ua-a1's memory weights reached them
O4 settings check the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "memory-settings" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL M: User two setting ua-a1's memory weights reached them
D2 the memory group reads the store it was given|packages/mindstone-gateway/src/agent-data-routes.ts|    paths: store.paths,\n    limit,{AND}  const memory = resolveWeightableMemories([id], { config: input.config, paths: store.paths }).get(id);{AND}    const undo = undoLearnedMemory({ config: loaded.config, paths: store.paths, id,{AND}    const memory = resolveWeightableMemories([id], { config: loaded.config, paths: store.paths }).get(id);|    paths: undefined,\n    limit,{AND}  const memory = resolveWeightableMemories([id], { config: input.config, paths: undefined }).get(id);{AND}    const undo = undoLearnedMemory({ config: loaded.config, paths: undefined, id,{AND}    const memory = resolveWeightableMemories([id], { config: loaded.config, paths: undefined }).get(id);|FAIL M: User one listing their own agent's learned memories
A1 an Admin does not own Users' agents (the memory routes)|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name.startsWith("memory") && caller.role === "admin" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL M: the Admin listing ua-a1's learned memories reached them
L1 a User store never resolves the install's local documents|packages/mindstone-core/src/memory/experiential-weights.ts|  const local = new Map((isUserAgentStore(paths) ? [] : (options.config?.memory?.localDocuments ?? [])).map((doc) => [doc.id, doc]));|  const local = new Map((options.config?.memory?.localDocuments ?? []).map((doc) => [doc.id, doc]));|FAIL M: the install's local document through ua-a1
D0m the admin learned list is today's (the install's memories kept)|packages/mindstone-gateway/src/agent-data-routes.ts|      if (owner === INSTALL_OWNER_KEY) ownerOf.set(id, "install");|      if (owner === INSTALL_OWNER_KEY) return false;|FAIL D0: the Admin's learned list on the admin route (on)
G1 a new route reader can't skip the sink|packages/mindstone-gateway/src/index.ts|    const answer = workingNoteAnswer(data.store, sessionKey, workingNoteSettingsView(gateConfig.config),|    void readWorkingNote(sessionKey, defaultAgentPaths());\n    const answer = workingNoteAnswer(data.store, sessionKey, workingNoteSettingsView(gateConfig.config),|FAIL S: index.ts handleAdminRequest
G2 a new module can't read a per-agent path unlisted|packages/mindstone-gateway/src/agent-data-extra.ts|{NEWFILE}|import { listLearnedMemories, type MindStoneConfig } from "@mindstone-agent/core";\nexport function extraLearned(config: MindStoneConfig {PIPE} undefined): number {\n  return listLearnedMemories({ config }).items.length;\n}\n|FAIL S: agent-data-extra.ts extraLearned listLearnedMemories
G3 one more default-store path in the admin handler, unlisted (#861)|packages/mindstone-gateway/src/index.ts|      indexMemoryNow(next, defaultAgentPaths());|      indexMemoryNow(next, defaultAgentPaths());\n      void defaultAgentPaths();|FAIL S: index.ts handleAdminRequest defaultAgentPaths: 4 use(s), the allowlist has 3
O7 the working note's clear checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "working-note" && req.method === "DELETE" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL W: User two clearing ua-a1's working note (c1) reached it
O8 the working note's replace checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "working-note" && req.method === "PUT" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL W: User two replacing ua-a1's working note (c1) reached it
D4 the working note's edits write the owner's store|packages/mindstone-gateway/src/agent-data-routes.ts|  writeWorkingNote({ version: 1, sessionKey: noteKey, items: [], pending: [], ...(note.retracted?.length ? { retracted: note.retracted } : {}), updatedAt: now.toISOString() }, store.paths);{AND}  writeWorkingNote({ ...note, items, updatedAt: now.toISOString() }, store.paths);|  writeWorkingNote({ version: 1, sessionKey: noteKey, items: [], pending: [], ...(note.retracted?.length ? { retracted: note.retracted } : {}), updatedAt: now.toISOString() }, undefined);{AND}  writeWorkingNote({ ...note, items, updatedAt: now.toISOString() }, undefined);|FAIL W: User one replacing their own agent's working note changed
LIM1 an edit over the item and length limits is refused|packages/mindstone-gateway/src/agent-data-routes.ts|  if (sent.length > WORKING_NOTE_MAX_ITEMS) return{AND}    if (text.length > WORKING_NOTE_ITEM_MAX_CHARS) return{AND}    if (line.length > WORKING_NOTE_ITEM_MAX_CHARS) return|  if (false) return{AND}    if (false) return{AND}    if (false) return|FAIL WE: 13 items
LIM2 an edit over the rendered cap is refused|packages/mindstone-gateway/src/agent-data-routes.ts|  if ((renderWorkingNote({ items: draft }, now) ?? "").length > WORKING_NOTE_MAX_CHARS) return|  if (false) return|FAIL WE: over the rendered cap
A3 a replace is audited|packages/mindstone-gateway/src/agent-data-routes.ts|    audit: { action: "working_note_replaced",{AND}itemIds: addedIds },|    audit: process.env.NEVER_MUT === "1" ? { action: "working_note_replaced",{AND}itemIds: addedIds } : undefined,|FAIL WA: the replace wasn't audited
A4 the replace's audit carries no text|packages/mindstone-gateway/src/agent-data-routes.ts|itemIds: addedIds },|itemIds: addedIds, text: items[0]?.text },|FAIL WA: the note's text reached the audit log
A5 a refusal never quotes the text|packages/mindstone-gateway/src/agent-data-routes.ts|an item's text is at most ${WORKING_NOTE_ITEM_MAX_CHARS} characters`);|an item's text is at most ${WORKING_NOTE_ITEM_MAX_CHARS} characters: ${text}`);|FAIL WE: a text of 201 characters: the refusal quoted the sent text
R1 a clear empties the queue|packages/mindstone-gateway/src/agent-data-routes.ts|items: [], pending: [], ...(note.retracted|items: [], pending: note.pending, ...(note.retracted|FAIL WE: a clear left the queue
R2 a replace keeps the taken-back list|packages/mindstone-gateway/src/agent-data-routes.ts|  writeWorkingNote({ ...note, items, updatedAt|  writeWorkingNote({ ...note, retracted: undefined, items, updatedAt|FAIL WE: a replace lost the taken-back list
R3 a replace keeps the queue|packages/mindstone-gateway/src/agent-data-routes.ts|  writeWorkingNote({ ...note, items, updatedAt|  writeWorkingNote({ ...note, pending: [], items, updatedAt|FAIL WE: a replace lost the queue
R4 a taken-back message never closes an owner's item|packages/mindstone-core/src/memory/working-note.ts|  const closed = items.filter((item) => item.origin !== "owner_edit" && item.source_entry_ids.every(|  const closed = items.filter((item) => item.source_entry_ids.every(|FAIL RC: an owner's item was closed by a taken-back message
R5 an owner's item survives a read|packages/mindstone-core/src/memory/working-note.ts|(item.origin === "owner_edit" ? item.source_entry_ids.length === 0 : item.source_entry_ids.length > 0)|item.source_entry_ids.length > 0|FAIL W: User one's replaced working note, read back
K1 an edit carrying the note's own markers is refused|packages/mindstone-gateway/src/agent-data-routes.ts|const FRAME_MARKER = /<\/?working-note/i;|const FRAME_MARKER = /(?!)/;|FAIL WE: the note's opening marker
RE1 the render shows an item's text as written (the shared check removed)|packages/mindstone-core/src/memory/working-note.ts|`- [${item.class}] ${workingNoteFrameText(item.text)}`|`- [${item.class}] ${item.text}`|FAIL WF: WF1 an owner's item spelled < /working-note >
RE2 only ASCII < is folded|packages/mindstone-core/src/memory/working-note.ts|(c === "<" {PIPE}{PIPE} c.normalize("NFKD").includes("<") ? "‹" : c)|(c === "<" ? "‹" : c)|FAIL WF: WF3 an owner's item in fullwidth
RE3 only the first < of an item is folded|packages/mindstone-core/src/memory/working-note.ts|/[^\x00-\x3b\x3d-\x7f]/gu|/[^\x00-\x3b\x3d-\x7f]/u|FAIL WF: WF5 an item whose second < makes the marker
X6 the fold is a hand list|packages/mindstone-core/src/memory/working-note.ts|c === "<" {PIPE}{PIPE} c.normalize("NFKD").includes("<") ? "‹" : c|"<\uff1c\ufe64\u226e".includes(c) ? "‹" : c|FAIL WF: WF9b the fold isn't computed with normalize
HD1 the header can carry <|packages/mindstone-core/src/memory/working-note.ts|The owner's newest message wins over it.";|The owner's newest message wins over it. <";|FAIL WF: WF9a the header
K2 the owner's check after cleaning|packages/mindstone-gateway/src/agent-data-routes.ts|    if (FRAME_MARKER.test(line)) return|    if (false) return|FAIL WE: a marker that cleaning would make
E5 the edits work with the note switched off|packages/mindstone-gateway/src/user-api.ts|    if (req.method === "DELETE") return workingNoteClearAnswer(|    if (req.method !== "GET" && config?.memory?.workingNote?.enabled === false) return { status: 409, body: { ok: false, error: "the working note is off" } };\n    if (req.method === "DELETE") return workingNoteClearAnswer(|FAIL WE: with the note switched off
V1 an owner's item is as important as an agent's save|packages/mindstone-gateway/src/agent-data-routes.ts|const OWNER_ITEM_IMPORTANCE = MEMORY_IMPORTANCE_BY_LEVEL[MEMORY_IMPORTANCE_BY_LEVEL.length - 1]!;|const OWNER_ITEM_IMPORTANCE = MEMORY_IMPORTANCE_BY_LEVEL[1]!;|FAIL WE: an owner's new item has the wrong shape
OE1 the maintainer can set owner_edit|packages/mindstone-core/src/memory/working-note.ts|      ...(addition.origin === "agent_save" ? { origin: addition.origin } : {}),|      ...(addition.origin ? { origin: addition.origin } : {}),|FAIL RC: a maintainer reply claiming owner_edit left an item in the note:
OE2 isItem accepts empty sources for any origin|packages/mindstone-core/src/memory/working-note.ts|(item.origin === "owner_edit" ? item.source_entry_ids.length === 0 : item.source_entry_ids.length > 0)|(item.origin === "owner_edit" ? item.source_entry_ids.length === 0 : item.source_entry_ids.length >= 0)|FAIL RC: an item with no sources that isn't the owner's was kept on read
OE3 a cited item is never the owner's edit|packages/mindstone-core/src/memory/working-note.ts|(item.origin === "owner_edit" ? item.source_entry_ids.length === 0 : item.source_entry_ids.length > 0)|(item.source_entry_ids.length > 0 {PIPE}{PIPE} item.origin === "owner_edit")|FAIL RC: a cited item marked owner_edit outlived its taken-back message
OE4 an update never keeps owner_edit on a cited addition|packages/mindstone-core/src/memory/working-note.ts|      ...(addition.origin === "agent_save" ? { origin: addition.origin } : {}),|      ...(addition.origin === "agent_save" {PIPE}{PIPE} (addition.origin && addition.source_entry_ids.length > 0) ? { origin: addition.origin } : {}),|FAIL RC: an update's cited addition claiming owner_edit wasn't kept
H2 the clear holds the agent's store|packages/mindstone-gateway/src/agent-data-routes.ts|unavailable: unknown; now?: Date }): RouteAnswer {\n  if (!input.hold()) return|unavailable: unknown; now?: Date }): RouteAnswer {\n  if (false) return|FAIL RC: a clear wrote into a store whose agent was removed after the owner check
CL1 an edit's new text passes data classification|packages/mindstone-gateway/src/agent-data-routes.ts|  const { policy } = input.classification;\n  if (policy.enabled) {|  const { policy } = input.classification;\n  if (policy.enabled && process.env.NEVER_MUT === "1") {|FAIL WC: credential text in a new item wasn't refused
CL2 an item kept by its id with new text is labeled|packages/mindstone-gateway/src/agent-data-routes.ts|wanted.filter((_, i) => items[i] === draft[i])|wanted.filter((item) => item.id === undefined)|FAIL WC: an item kept by its id with new text above what memory keeps wasn't refused
CL3 an edit raises the conversation's level|packages/mindstone-gateway/src/agent-data-routes.ts|    raiseConversationLevel(policy, { sessionKey: noteKey,|    if (process.env.NEVER_MUT === "1") raiseConversationLevel(policy, { sessionKey: noteKey,|FAIL WC: an edit's card number didn't raise the conversation's level
CL4 an item not kept as it is is labeled|packages/mindstone-gateway/src/agent-data-routes.ts|wanted.filter((_, i) => items[i] === draft[i])|wanted.filter((item) => item.id === undefined {PIPE}{PIPE} !note.items.some((s) => s.id === item.id && s.text === item.text))|FAIL WC: an owner's copy of a cited item outlived its message's level
CL5 an edit at the conversation's level still raises|packages/mindstone-gateway/src/agent-data-routes.ts|  raiseConversationLevel,{AND}    raiseConversationLevel(policy, { sessionKey: noteKey,|  raiseConversationLevel,\n  readConversationSidecar,\n  sidecarLevel,{AND}    if (sidecarLevel(policy, readConversationSidecar(noteKey, { paths: store.paths }))?.level !== level) raiseConversationLevel(policy, { sessionKey: noteKey,|FAIL WC: an edit at the conversation's own level added no raise of its own
CL6 an edit with invalid classification settings names the settings|packages/mindstone-gateway/src/agent-data-routes.ts|  if (input.classification.invalid) return|  if (process.env.NEVER_MUT === "1") return|FAIL WC: an edit with invalid classification settings wasn't refused for the settings
CL7 an expired item sent again is labeled|packages/mindstone-gateway/src/agent-data-routes.ts|wanted.filter((_, i) => items[i] === draft[i])|wanted.filter((item, i) => items[i] === draft[i] && !note.items.some((s) => s.id === item.id && s.class === item.class && s.text === item.text))|FAIL WC: an expired item sent again wasn't labeled
CL8 the edit's raise counts only a raise no turn's drop removes|packages/mindstone-core/src/classification/sidecar.ts|!raise.userTextHash && (!input.durableOnly {PIPE}{PIPE} !raise.runId) && levelRank|!raise.userTextHash && levelRank|FAIL WC: after a turn's run-tied raise was dropped, the level didn't hold the edit's text
CL9 a chat turn's raise still counts a run-tied raise|packages/mindstone-core/src/classification/sidecar.ts|!raise.userTextHash && (!input.durableOnly {PIPE}{PIPE} !raise.runId) && levelRank|!raise.userTextHash && !raise.runId && levelRank|FAIL WC: a chat turn's raise beside a run-tied raise at its level added another
RK1 the note's read follows the turn's key|packages/mindstone-gateway/src/agent-data-routes.ts|    sessionKey = conversationTurnKey(baseSessionKey, classification, store.paths);|    sessionKey = baseSessionKey;|FAIL RS: after a connector conversation's reset, the admin route showed a note its turn doesn't read
RK2 the note's edits follow the turn's key|packages/mindstone-gateway/src/agent-data-routes.ts|    return conversationTurnKey(store.sessionKeyFor(conversationId), classification, store.paths);|    return store.sessionKeyFor(conversationId);|FAIL RS: after a rotation, the owner's PUT didn't edit the rotated key's note
RK3 the turn and the routes take the key from one function|packages/mindstone-gateway/src/index.ts|  const sessionKey = conversationTurnKey(baseSessionKey, connectorClassification, store.paths);{AND}  recordTurnClassification,\n  withConversationClassificationLock,|  const sessionKey = connectorClassification.enabled ? rotatedSessionKey(baseSessionKey, { paths: store.paths }) : baseSessionKey;{AND}  recordTurnClassification,\n  rotatedSessionKey,\n  withConversationClassificationLock,|FAIL RK: the turn's key is rotated outside conversationTurnKey
RK4 a User agent's turn takes its key from conversationTurnKey|packages/mindstone-gateway/src/index.ts|        sessionKey: conversationTurnKey(userAgentSessionKey(caller, agentId, forwarded.conversationId), classificationPolicyFor(config), owned.paths),|        sessionKey: userAgentSessionKey(caller, agentId, forwarded.conversationId),|FAIL RS: after a rotation, the owner's next turn wasn't given the owner's edit
RK5 the note's key is the conversation's own with classification off|packages/mindstone-gateway/src/agent-data-routes.ts|  return classification.enabled ? rotatedSessionKey(baseSessionKey, { paths }) : baseSessionKey;|  return rotatedSessionKey(baseSessionKey, { paths });|FAIL RS: with classification off, the admin route didn't read the conversation's own key
O9 the person's mark checks the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "memory-feedback" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL X: User one: POST on another User's agent
O10 a conversation's memories check the owner|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "conversation-memories" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });|FAIL X: User one: GET on another User's agent
D5 the person's mark writes the store it was given|packages/mindstone-gateway/src/agent-data-routes.ts|  adminMayManageMemory,\n{AND}...(id !== memory.memoryId ? { chunkId: id } : {}), paths: store.paths });|  adminMayManageMemory,\n  defaultAgentPaths,\n{AND}...(id !== memory.memoryId ? { chunkId: id } : {}), paths: defaultAgentPaths() });|FAIL MF: User one's mark changed
X1e the person's mark never falls back to the default store's memories|packages/mindstone-gateway/src/agent-data-routes.ts|  adminMayManageMemory,\n{AND}    const memory = resolveWeightableMemories([id], { paths: store.paths, config: loaded.config }).get(id);|  adminMayManageMemory,\n  defaultAgentPaths,\n{AND}    const memory = resolveWeightableMemories([id], { paths: store.paths, config: loaded.config }).get(id) ?? resolveWeightableMemories([id], { config: loaded.config, paths: defaultAgentPaths() }).get(id);|FAIL S: agent-data-routes.ts calls resolveWeightableMemories without the sink's store
G4 the admin mark route reads past the sink, unlisted|packages/mindstone-gateway/src/index.ts|    const answer = await memoryFeedbackAnswer(data.store,|    void readTranscriptEntries("x");\n    const answer = await memoryFeedbackAnswer(data.store,|FAIL S: index.ts handleAdminRequest readTranscriptEntries
MF9 an id that doesn't resolve listed with its title|packages/mindstone-gateway/src/agent-data-routes.ts|    if (memory === undefined) continue;\n|    if (memory === undefined) { byMemory.set(id, { how: seen.how, lastAt: seen.lastAt, ...(seen.title !== undefined ? { title: seen.title } : {}), canMark: true }); continue; }\n|FAIL MF: admin two's list names admin one's undone memory
MF10 a transcript chunk that doesn't resolve listed with its title|packages/mindstone-gateway/src/agent-data-routes.ts|    if (memory === undefined) continue;\n|    if (memory === undefined) { if (id.startsWith("transcript:")) byMemory.set(id, { how: seen.how, lastAt: seen.lastAt, ...(seen.title !== undefined ? { title: seen.title } : {}), canMark: true }); continue; }\n|FAIL MF: admin two's list names a transcript chunk that no longer resolves
MF11 LOG.md listed|packages/mindstone-gateway/src/agent-data-routes.ts|    if (memory === undefined) continue;\n|    if (memory === undefined) { if (id.startsWith("log:")) byMemory.set(id, { how: seen.how, lastAt: seen.lastAt, canMark: true }); continue; }\n|FAIL MF: the Admin's list names LOG.md
MF12 the install's learned memory listed for an admin|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;|FAIL MF: the Admin's list names the install's learned memory
MF13 an unmarkable memory listed with canMark false|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    item.canMark = true;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;{AND}    item.canMark = mayWeighMemory(memory, input.callerKey);|FAIL MF: a listed memory isn't markable (/admin/conversations/c1/memories)
D6 a conversation's memories read the store they were given|packages/mindstone-gateway/src/agent-data-routes.ts|    entries = readTranscriptEntries(conversationTurnKey(store.sessionKeyFor(input.conversationId), input.classification, store.paths), { paths: store.paths });|    entries = readTranscriptEntries(conversationTurnKey(store.sessionKeyFor(input.conversationId), input.classification, store.paths));|FAIL MF: User one listing their own agent's conversation
EOT

# The unmutated build, for each file a mutant edits: a mutant is in the build when its built file differs from this.
if ! anchors_only; then
  build || { tail -20 "${WORK}/build.log"; echo "the unmutated tree does not build"; exit 1; }
  mkdir -p "${WORK}/baseline"
  while IFS='|' read -r _ file _; do
    [[ -n "${file}" ]] || continue
    out="${WORK}/tree/$(built_of "${file}")"
    [[ -f "${out}" ]] && cp "${out}" "${WORK}/baseline/${file//\//_}.js"
  done <<<"${MUTANTS}"
fi

killed=0
ran=0
survived=()
broken=()
wrong=()
table=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  if anchors_only; then
    # The anchors are checked against the working tree (each mutant on its own): a new file must not exist yet.
    if [[ "${find}" == "{NEWFILE}" ]]; then
      if [[ -e "${file}" ]]; then anchors_stale "${name}" "${file} already exists"; else anchors_ok; fi
      continue
    fi
    if ANCHOR_FIND="${find}" python3 - "${file}" <<'PY'
import os, sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path = sys.argv[1]
finds = [unescape(part) for part in os.environ["ANCHOR_FIND"].split("{AND}")]
if not os.path.isfile(path):
    sys.exit(f"no file {path}")
text = open(path).read()
for k, find in enumerate(finds):
    if text.count(find) != 1:
        sys.exit(f"edit {k + 1}: found {text.count(find)} times, wanted exactly 1: {find.splitlines()[0][:100]!r}")
    text = text.replace(find, "\0" * len(find), 1)
PY
    then anchors_ok; else anchors_stale "${name}" "a text to find isn't there exactly once"; fi
    continue
  fi
  ran=$((ran + 1))
  rsync -a --delete "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import os, sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], [unescape(part) for part in sys.argv[2].split("{AND}")], [unescape(part) for part in sys.argv[3].split("{AND}")]
if finds == ["{NEWFILE}"]:
    if os.path.exists(path):
        sys.exit(f"{path} already exists")
    open(path, "w").write(replaces[0])
    sys.exit(0)
if len(finds) != len(replaces):
    sys.exit("the text to find and the replacement have different numbers of edits")
text = open(path).read()
for k, (find, replace) in enumerate(zip(finds, replaces)):
    if text.count(find) != 1:
        sys.exit(f"edit {k + 1}: the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then broken+=("${name} (text not found once)"); table+=("${name}|not applied|no"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; table+=("${name}|does not build|no"); continue; fi
  built="${WORK}/tree/$(built_of "${file}")"
  # The built file parses, and the mutant is in it: the replacement is there and the original is not.
  if ! node --check "${built}" 2>"${WORK}/check.log"; then broken+=("${name} (node --check fails on ${built#"${WORK}/tree/"})"); table+=("${name}|node --check fails|no"); continue; fi
  # The mutant is in what was built: the built file differs from the unmutated build's (a new module: it was built).
  baseline="${WORK}/baseline/${file//\//_}.js"
  if [[ -f "${baseline}" ]] && cmp -s "${built}" "${baseline}"; then broken+=("${name} (not in the build)"); table+=("${name}|not in the build|yes"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
    table+=("${name}|survived|yes")
  elif [[ -z "${expect}" ]] || ! grep -m1 -E '^FAIL' "${WORK}/smoke.log" | grep -qF -- "${expect}"; then
    # The smoke failed, but not on the check this mutant is for (or its first failure isn't that check): not a kill.
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "WRONG CHECK: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
    table+=("${name}|wrong check|yes")
  else
    killed=$((killed + 1))
    line="$(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
    echo "killed: ${name} (${line})"
    table+=("${name}|killed: ${line}|yes")
  fi
done <<<"${MUTANTS}"
# anchors_finish exits; the EXIT trap above counts a run that stopped before REACHED_END as a failure.
if anchors_only; then REACHED_END=1; anchors_finish agent-data-routes "exactly once"; fi
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

echo "mutant | outcome | compiled"
printf '%s\n' "${table[@]}"
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "Agent data routes mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
REACHED_END=1
echo "Agent data routes mutation check passed: all ${killed} mutants killed."
