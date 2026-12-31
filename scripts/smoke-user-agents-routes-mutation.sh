#!/usr/bin/env bash
# Mutation check for a User's own agents through /user/agents (#391, second slice, part b): each refusal and check is turned off
# in a copy of the tree, the copy is built, and scripts/smoke-user-agents-routes.sh must fail on the check named for that mutant (its first FAIL line must contain the
# mutant's expected text). A mutant that leaves the smoke green, or that fails some other check first, fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+130), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-mutation.XXXXXX")"
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap (and $? reads 0 inside it), so a run that didn't reach its end is a failure here unless it exited non-zero itself.
trap 'status=$?; rm -rf "${WORK}"; if [[ "${status}" -eq 0 && "${REACHED_END:-}" != "1" ]]; then echo "User agent routes mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== User agent routes mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-user-agents-routes.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^User agent routes smoke test passed.$" "${WORK}/smoke.log"
}


# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill). A mutant with more
# than one edit in its file separates them with {AND} in both the text to find and the replacement; each edit's text is
# found exactly once in the file as the edits before it left it.
#
# Not here, with reasons (each is defense in depth behind a check that is mutated here, and stays):
# - the agents folder's realpath check alone: an agents folder that is a link is refused by its lstat first; the
#   realpath check catches a folder of another case on a case-insensitive disk. U13 turns both off at once.
# - a new agent's folder made without `recursive` and checked after mkdir (found by its exact name, agentFolder, and by
#   realpath), and its IDENTITY.md and USER.md opened with O_EXCL and O_NOFOLLOW: the id is only used when nothing of
#   that name is in the agents folder in any case (U12c), so these only matter in a race with another writer to the
#   host's data folder.
# - the cleanup of a failed create checking that the folder it removes is a real folder whose parent is the agents
#   folder: the folder was made by that create's own mkdir just before, so these only matter in a race. Its removal
#   itself is mutated (U39, U39b).
# - the realpath check in removeUserAgentFolder (the old U33c): a folder of another case is now refused by the exact-name
#   lookup before it (U33f, U33g, U33h), whatever realpath returns, so with the lookup in place the realpath check alone
#   is defense in depth (a folder swapped in between two system calls). Turned off alone it survives on a
#   case-insensitive disk, which is the point: the removal no longer depends on realpath returning the stored case.
# - the exact-name lookup in writeUserAgentIdentity: its folder is the one the store resolution already found by its
#   exact name (storeStaysInPlace, mutated in smoke-agent-paths-mutation.sh), so it only matters in a race.
# - the index read with O_NOFOLLOW: the lstat before it refuses a link first. U29 turns both off at once.
# - the `gone` results under the index lock (PATCH and DELETE): a mutant that drops one can't compile, since the record
#   is used right after. With Users' agents on, signed identity is always enforced (#394), and the identity check reads
#   a signed request's whole body before any route runs, so a PATCH whose body arrives after a removal reaches the route
#   after it and is refused by its owner check (GR6c checks the 404 and that nothing is written): PATCH's `gone` can't be
#   reached over HTTP. DELETE has no await between its owner check and the lock, so its `gone` is reached only by
#   another process writing the index.
# - the owner key read untrimmed (the old U17c): the gateway's one reader of the forwarded user (forwardedUserOf, in
#   identity-signature.ts since #394) still trims, but with Users' agents on, a signed value that trimming would change
#   is refused by the identity check (identity_signature_invalid; GR2 sends a signed user id ending in 0xA0 to a route
#   and a turn), so an untrimmed read can't change an owner here. That value rule is pinned by the signed identity
#   smoke's own vectors and mutants (smoke-signed-identity-mutation.sh).
# - C1 and C2 over HTTP: the identity check records exactly the headers the request carries, so a route reading the raw
#   role header instead of the record behaves the same on every request that reaches it. UR6 kills both by calling the
#   gateway's userApiDeps() with a request whose record differs from its raw headers.
# - the `claimsUserAgent(id) ?` guard and `|| !owned.record` on each agent route: turnAgentStore gives a User agent's
#   store only with its record, and any other id has no record, so each is behind the other (U2, U3, U19, U19b, W1).
# - the PATCH's IDENTITY.md write turned into a refusal when it fails: no write fails in this smoke.
# - the re-embed job inside inLiveStore: it runs only when an embedding provider is set and the agent has chunks from
#   another embedding model (createMemoryEmbeddingProvider returns none here: this smoke sets no embedder, so
#   queueMemoryReembed returns before any write); it uses the same wrapper as the four jobs H5 to H8 mutate.
# - holdStoreFor's own check that the store is still live: a turn's owner check (turnAgentStore) reads the same index
#   just before it, in the same tick, so a turn can't reach the hold for an agent already marked removed.
# - the route's mapping of the writer's `record_invalid` to a 422: the model choices already keep to the same rule (U37),
#   so the route never sends such a model to the writer; U38 tests the writer's own refusal.
# - the approved memory folder's realpath check: each folder on the way is refused when it is a link (U20), so the
#   realpath check only catches a link swapped in between two system calls.
# - the cap and the write in one synchronous section under the index lock: there is no await between them, so no
#   single edit moves the cap "outside the lock"; U6 removes the lock itself (another process holding it).
# - the PATCH and DELETE lookups under the lock by id only: ownership was checked just before (U2, U3), and an id is
#   never given to another owner.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
U16 the routes with Users' agents off|packages/mindstone-gateway/src/user-api.ts|  if (!multiUserEnabled(config) && !unlinkWhileOff) return deps.sendJson(res, 404, USER_API_DISABLED);|  if (false) return deps.sendJson(res, 404, USER_API_DISABLED);|FAIL GR2: with Users' agents off
U17 the routes without the admin credential|packages/mindstone-gateway/src/user-api.ts|  if (!gate.allowed) return deps.sendJson(|  if (!gate.allowed && process.env.NEVER_MUT === "1") return deps.sendJson(|FAIL GR2: without the admin credential
U17b a request with no user gets an owner|packages/mindstone-gateway/src/index.ts|    callerOf: (req) => turnCallerOf(forwardedUser(req), roleHeaderSentOf(req)),|    callerOf: (req) => turnCallerOf({ ...forwardedUser(req), userId: forwardedUser(req).userId ?? "anyone" }, true),|FAIL UR6: raw headers with nothing recorded
U1 the list not filtered by owner|packages/mindstone-gateway/src/user-api.ts|    .filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|    .filter((agent) => tryPathsForAgent(agent.id, { config }).ok)|FAIL GR1: User 1's list
U2 PATCH skips the owner check|packages/mindstone-gateway/src/user-api.ts|deps.agentStore(id, config, caller) : undefined; // patch|deps.agentStore(id, config, { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === id)?.ownerKey }) : undefined; // patch|FAIL GR2: User 2 renaming User 1's agent
U3 DELETE skips the owner check|packages/mindstone-gateway/src/user-api.ts|deps.agentStore(id, config, caller) : undefined; // delete|deps.agentStore(id, config, { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === id)?.ownerKey }) : undefined; // delete|FAIL GR2: User 2 removing User 1's agent
U19 the approvals queue skips the owner check|packages/mindstone-gateway/src/user-api.ts|deps.agentStore(id, config, caller) : undefined; // approvals list|deps.agentStore(id, config, { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === id)?.ownerKey }) : undefined; // approvals list|FAIL GR2: User 2 reading User 1's agent's approvals
U19b a decision skips the owner check|packages/mindstone-gateway/src/user-api.ts|deps.agentStore(id, config, caller) : undefined; // approvals decide|deps.agentStore(id, config, { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === id)?.ownerKey }) : undefined; // approvals decide|FAIL GR2: User 2 approving on User 1's agent
U19c the queue shows another agent's proposals|packages/mindstone-gateway/src/user-api.ts|  return action.ownerKey === ownerKey && action.agentId === agentId && action.kind === "memory_write";|  return action.ownerKey === ownerKey && action.kind === "memory_write";|FAIL GR8: the owner's queue for one agent
U19d the queue shows another owner's proposals|packages/mindstone-gateway/src/user-api.ts|  return action.ownerKey === ownerKey && action.agentId === agentId && action.kind === "memory_write";|  return action.agentId === agentId && action.kind === "memory_write";|FAIL GR8: the owner's queue for one agent
U19e the queue shows other kinds|packages/mindstone-gateway/src/user-api.ts|  return action.ownerKey === ownerKey && action.agentId === agentId && action.kind === "memory_write";|  return action.ownerKey === ownerKey && action.agentId === agentId;|FAIL GR8: the owner's queue for one agent
U19f a decision finds any proposal|packages/mindstone-gateway/src/user-api.ts|    const action = store.get(approvalId, (entry) => ownersApproval(entry, ownerKey, id));|    const action = store.get(approvalId);|FAIL GR8: User 2 approving User 1's proposal
W1 the routes are given a store resolver with no owner check|packages/mindstone-gateway/src/index.ts|    agentStore: turnAgentStore,|    agentStore: (agentId, config) => { const r = tryPathsForAgent(agentId, { config }); return r.ok ? { ...r, record: userAgentRecord(r.paths.dataDir, agentId) } : r; },|FAIL GR2: User 2 renaming User 1's agent
U18 the 404 body says the agent exists|packages/mindstone-gateway/src/user-api.ts|    deps.sendJson(res, 404, deps.agentUnavailableBody);|    deps.sendJson(res, 404, readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === agentId) ? { ...Object(deps.agentUnavailableBody), exists: true } : deps.agentUnavailableBody);|FAIL GR2: User 2 renaming User 1's agent
U4 the owner taken from the body|packages/mindstone-gateway/src/user-api.ts|      created = createUserAgent(paths.dataDir, {\n        ownerKey,|      created = createUserAgent(paths.dataDir, {\n        ownerKey: typeof body.ownerKey === "string" ? body.ownerKey : ownerKey,|FAIL GR2: an owner key in the body was used
U5 the cap dropped|packages/mindstone-core/src/paths/user-agent-index.ts|    if (count >= input.maxPerOwner) return|    if (false) return|FAIL GR3: a sixth agent
U5b the cap not read from the config|packages/mindstone-gateway/src/user-api.ts|        maxPerOwner: maxAgentsPerUser(config),|        maxPerOwner: 5,|FAIL GR3: multiUser.maxAgentsPerUser 2
U5c the cap setting ignored|packages/mindstone-core/src/paths/user-agent-index.ts|  return typeof value === "number" && Number.isInteger(value) && value >= 1 && value <= MAX_AGENTS_PER_USER_LIMIT ? value : DEFAULT_MAX_AGENTS_PER_USER;|  return DEFAULT_MAX_AGENTS_PER_USER;|FAIL UR4: the cap
U5d the cap setting not validated|packages/mindstone-core/src/wizard/config.ts|    if (maxAgents !== undefined && (|    if (process.env.NEVER_MUT === "1" && (|FAIL UR4: multiUser.maxAgentsPerUser
U6 the index written without its lock|packages/mindstone-core/src/paths/user-agent-index.ts|  return withFileLock(`${path}.lock`, "the agent index",|  return withFileLock(`${path}.lock-${process.pid}-${Math.random()}`, "the agent index",|FAIL GR3: a create while another holds the index lock
U21 a name taken by the owner accepted|packages/mindstone-core/src/paths/user-agent-index.ts|    if (owned.some((agent) => userAgentNameKey(agent.name) === userAgentNameKey(input.name))) return|    if (false) return|FAIL GR2: a name taken in another case
U21b names compared in one case only|packages/mindstone-core/src/paths/user-agent-index.ts|  return name.trim().normalize("NFKC").toLowerCase();|  return name.trim();|FAIL GR2: a name taken in another case
U21c a rename to a taken name accepted|packages/mindstone-gateway/src/user-api.ts|        if (name !== current.name && draft.agents.some(|        if (name !== current.name && process.env.NEVER_MUT === "1" && draft.agents.some(|FAIL GR2: a rename to another agent's name
U7 a model outside the choices accepted|packages/mindstone-gateway/src/user-api.ts|    if (typeof body.model !== "string" {PIPE}{PIPE} !choices.models.includes(body.model)) return refuse(422,|    if (typeof body.model !== "string") return refuse(422,|FAIL GR4: a model outside the choices
U8 a list that can't be read allows the default|packages/mindstone-gateway/src/user-api.ts|  if (allowlist.kind === "invalid") return { ok: false, code: "model_list_invalid", error: MODEL_LIST_INVALID_TEXT };|  if (false) return { ok: false, code: "model_list_invalid", error: MODEL_LIST_INVALID_TEXT };|FAIL UR3: a list that can't be read
U9 with no list, any model accepted|packages/mindstone-gateway/src/user-api.ts|!choices.models.includes(body.model)) return refuse(422,|!(installModelAllowlist(config).kind === "unset" {PIPE}{PIPE} choices.models.includes(body.model))) return refuse(422,|FAIL GR4: a model outside the choices
U9b no model offered reads as choices|packages/mindstone-gateway/src/user-api.ts|  return models.length ? { ok: true, models } : { ok: false, code: "no_models", error: NO_MODELS_TEXT };|  return { ok: true, models };|FAIL UR3: no routing.defaultModel
U9c an agent alias offered as a model|packages/mindstone-gateway/src/user-api.ts|  const candidates = (allowlist.kind === "list" ? [...allowlist.ids] : fallback ? [fallback] : []).filter((model) => !namesAnAgent(model));|  const candidates = allowlist.kind === "list" ? [...allowlist.ids] : fallback ? [fallback] : [];|FAIL UR3: an agent alias as the default
U9d a model the install can't run offered|packages/mindstone-gateway/src/user-api.ts|  for (const model of candidates) if (isRecordModelId(model) && (await available(model))) models.push(model);|  for (const model of candidates) if (isRecordModelId(model)) models.push(model);|FAIL UR3: a list's choices
U9e the creation refusal with no model dropped|packages/mindstone-gateway/src/user-api.ts|    if (!choices.ok) return refuse(503, { error: choices.error, code: choices.code, field: "model" });|    if (!choices.ok) return refuse(422, { error: modelNotAllowedText([]), code: "model_not_allowed", field: "model" });|FAIL GR3b: creates with a model no record can keep
U10 the model changed by PATCH not refused|packages/mindstone-gateway/src/user-api.ts|    if (Object.hasOwn(body, "model")) return refuse(403,|    if (false) return refuse(403,|FAIL GR4: changing the model
U10b confirmModelChange from a User not refused|packages/mindstone-gateway/src/user-api.ts|    if (Object.hasOwn(body, "confirmModelChange")) return refuse(403,|    if (false) return refuse(403,|FAIL GR4: confirmModelChange
U11 Ranked Recall at creation not from memory.autoRecall|packages/mindstone-gateway/src/user-api.ts|        rankedRecall: typeof body.rankedRecall === "boolean" ? body.rankedRecall : isAutoRecallEnabled(config),|        rankedRecall: typeof body.rankedRecall === "boolean" ? body.rankedRecall : true,|FAIL GR1: Ranked Recall at creation
U11b the form's Ranked Recall default not from memory.autoRecall|packages/mindstone-gateway/src/user-api.ts|      rankedRecallDefault: isAutoRecallEnabled(config),|      rankedRecallDefault: true,|FAIL GR1: Ranked Recall at creation
U22 Ranked Recall as text at creation|packages/mindstone-gateway/src/user-api.ts|    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" });|    if (false) return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" });|FAIL GR2: Ranked Recall as text
U22b Ranked Recall as a number in a PATCH|packages/mindstone-gateway/src/user-api.ts|    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" }, id);|    if (false) return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" }, id);|FAIL GR2: Ranked Recall as a number
U23 a name not checked at creation|packages/mindstone-gateway/src/user-api.ts|    if (nameProblem) return refuse(422,|    if (nameProblem && process.env.NEVER_MUT === "1") return refuse(422,|FAIL GR2: an empty name
U23b a name with a line break or hidden characters|packages/mindstone-gateway/src/user-api.ts|  if (NAME_REFUSED.test(value)) return|  if (false) return|FAIL UR4: the name
U23c a long name|packages/mindstone-gateway/src/user-api.ts|  if (length > USER_AGENT_NAME_MAX_CHARS) return|  if (false) return|FAIL UR4: the name
U23d a name not checked in a PATCH|packages/mindstone-gateway/src/user-api.ts|      if (problem) return refuse(422, { error: problem, code: "name_invalid"|      if (problem && process.env.NEVER_MUT === "1") return refuse(422, { error: problem, code: "name_invalid"|FAIL GR2: a rename with a line break
U24 a purpose not checked at creation|packages/mindstone-gateway/src/user-api.ts|    if (purposeProblem) return refuse(422,|    if (purposeProblem && process.env.NEVER_MUT === "1") return refuse(422,|FAIL GR2: a purpose with a line break
U24b a purpose not checked in a PATCH|packages/mindstone-gateway/src/user-api.ts|      if (problem) return refuse(422, { error: `The purpose ${problem}.`,|      if (problem && process.env.NEVER_MUT === "1") return refuse(422, { error: `The purpose ${problem}.`,|FAIL GR2: a purpose change
U25 a PATCH with no etag|packages/mindstone-gateway/src/user-api.ts|    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (body.name !== undefined) {|    if (false) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (body.name !== undefined) {|FAIL GR2: a rename with no etag
U25b a DELETE with no etag|packages/mindstone-gateway/src/user-api.ts|    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (deps.storeBusy(id))|    if (false) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (deps.storeBusy(id))|FAIL GR2: a removal with no etag
U25c If-Match * taken as an etag|packages/mindstone-gateway/src/user-api.ts|  if (!value {PIPE}{PIPE} value === "*" {PIPE}{PIPE} /(^{PIPE},)\s*W\//i.test(value)) return undefined;|  if (!value) return undefined;|FAIL GR2: a rename with If-Match *
U26 a PATCH with an old etag|packages/mindstone-gateway/src/user-api.ts|        if (userAgentEtag(current) !== ifMatch) return { result: { kind: "stale"|        if (process.env.NEVER_MUT === "1") return { result: { kind: "stale"|FAIL GR2: a rename with an old etag
U26b a DELETE with an old etag|packages/mindstone-gateway/src/user-api.ts|        if (userAgentEtag(current) !== ifMatch) return { result: "stale"|        if (process.env.NEVER_MUT === "1") return { result: "stale"|FAIL GR2: a removal with an old etag
U27 a PATCH with nothing to change|packages/mindstone-gateway/src/user-api.ts|    if (body.name === undefined && body.purpose === undefined && body.rankedRecall === undefined) return|    if (false) return|FAIL GR2: a rename with nothing to change
U15 an agent removed while it answers|packages/mindstone-gateway/src/user-api.ts|    if (deps.storeBusy(id)) return refuse(409,|    if (false) return refuse(409,|FAIL GR6: removing an agent while it answers
U15b the running check asks by session key|packages/mindstone-gateway/src/index.ts|    storeBusy: (storeKey) => runManager.listActive(undefined, storeKey).length > 0,|    storeBusy: (storeKey) => runManager.listActive(storeKey).length > 0,|FAIL GR6: removing an agent while it answers
U31 IDENTITY.md not rewritten on a purpose change|packages/mindstone-gateway/src/user-api.ts|        if (fields.includes("name") {PIPE}{PIPE} fields.includes("purpose")) {|        if (fields.includes("name")) {|FAIL GR1: a purpose change did not reach IDENTITY.md
U32 the entry kept once the removal finished|packages/mindstone-gateway/src/user-api.ts|    return { result: undefined, write: true };|    return { result: undefined, write: false };|FAIL GR1: Writer's folder or record
U33 the folder kept on removal|packages/mindstone-gateway/src/user-api.ts|    removeUserAgentFolder(dataDir, agentId);\n  } catch {|    void agentId;\n  } catch {|FAIL GR1: removing Writer
U33b a removal follows a link in the agent's place|packages/mindstone-core/src/paths/user-agent-index.ts|  if (!stat.isDirectory()) {\n    unlinkSync(agentRoot);\n    return true;\n  }|  if (!stat.isDirectory()) return false;|FAIL UR2: removing an agent folder that is a link
U33f the folder lookup takes a name of another case for the agent's|packages/mindstone-core/src/paths/agent-folder.ts|  const exact = names.find((name) => name === id);|  const exact = names.find((name) => foldedName(name) === foldedName(id));|FAIL UR2: the folder lookup did not refuse a listing with the name in another case
U33g the folder lookup's refusal of another case dropped|packages/mindstone-core/src/paths/agent-folder.ts|  if (names.some((name) => name !== exact && foldedName(name) === key)) return|  if (process.env.NEVER_MUT === "1" && names.some((name) => name !== exact && foldedName(name) === key)) return|FAIL UR2: the folder lookup did not refuse a listing with the name in another case
U33h a removal looks its folder up only after the link branch|packages/mindstone-core/src/paths/user-agent-index.ts|  if (!agentFolder(agentsDir, id).ok) return false; // remove: before the lstat and the link branch\n  let stat;\n  try {\n    stat = lstatSync(agentRoot);\n  } catch {\n    return false;\n  }\n  if (!stat.isDirectory()) {\n    unlinkSync(agentRoot);\n    return true;\n  }|  let stat;\n  try {\n    stat = lstatSync(agentRoot);\n  } catch {\n    return false;\n  }\n  if (!stat.isDirectory()) {\n    unlinkSync(agentRoot);\n    return true;\n  }\n  if (!agentFolder(agentsDir, id).ok) return false; // remove: after the link branch|FAIL UR2: removing an agent folder removed a folder or a link of another case
U33i the folder lookup doesn't ask the disk when no entry has the exact name|packages/mindstone-core/src/paths/agent-folder.ts|  try {\n    lstatSync(join(agentsDir, id));\n    return { ok: false, reason: "case_twin" };\n  } catch (error) {\n    const code = (error as NodeJS.ErrnoException).code;\n    // ENAMETOOLONG: a name this disk can't store can't be stored under another spelling either.\n    return { ok: false, reason: code === "ENOENT" {PIPE}{PIPE} code === "ENAMETOOLONG" ? "missing" : "unreadable" };\n  }\n}|  void lstatSync;\n  return match;\n}|FAIL UR2: the agent's store or removal reached another entry this disk treats as its name
U33j the folder lookup asks the disk for a name that isn't one name|packages/mindstone-core/src/paths/agent-folder.ts|  if (match.reason === "case_twin" {PIPE}{PIPE} !isOneName(id)) return match;|  if (match.reason === "case_twin" {PIPE}{PIPE} (process.env.NEVER_MUT === "1" && !isOneName(id))) return match;|FAIL UR2: the folder lookup did not take
U33k a name too long for the disk reads as unreadable|packages/mindstone-core/src/paths/agent-folder.ts|code === "ENOENT" {PIPE}{PIPE} code === "ENAMETOOLONG" ? "missing"|code === "ENOENT" ? "missing"|FAIL UR2: a name too long for this disk
U39 a create that fails after its mkdir keeps its folder|packages/mindstone-core/src/paths/user-agent-index.ts|      removeNewAgentFolder(agentsDir, agentRoot, made);\n      throw error;|      void removeNewAgentFolder;\n      throw error;|FAIL UR2: a create that failed after its mkdir left its folder
U39b a failed create's cleanup goes through the exact-name lookup|packages/mindstone-core/src/paths/user-agent-index.ts|      removeNewAgentFolder(agentsDir, agentRoot, made);\n      throw error;|      void removeNewAgentFolder;\n      removeUserAgentFolder(dataDir, id);\n      throw error;|FAIL UR2: a create that failed after its mkdir left its folder
U43 the doctor doesn't name a User agent behind an entry of another case|packages/mindstone-core/src/doctor/doctor.ts|      if (twins.length) check(|      if (false) check(|FAIL GR11b: the doctor's line for a User agent behind an entry of another case
U44 a removal an entry of another case blocks says to send it again|packages/mindstone-gateway/src/user-api.ts|  return !left.ok && left.reason === "case_twin" ? REMOVAL_BLOCKED_TEXT : REMOVAL_UNFINISHED_TEXT;|  void left;\n  void REMOVAL_BLOCKED_TEXT;\n  return REMOVAL_UNFINISHED_TEXT;|FAIL GR11b: a removal an entry of another case blocks says to send it again
U45 a removal finishes with an entry of another case in its place|packages/mindstone-gateway/src/user-api.ts|  if (left.ok {PIPE}{PIPE} left.reason !== "missing") return false;|  if (left.ok) return false;|FAIL GR11b: a removal finished with an entry of another case in its place
U12 a new id may be a config agent id|packages/mindstone-core/src/paths/user-agent-index.ts|  if (configAgentIds.some((key) => key.toLowerCase() === id)) return false;|  if (false) return false;|FAIL UR2: a new id took one already in use
U12b a new id may be in the index|packages/mindstone-core/src/paths/user-agent-index.ts|  if (inIndex.has(id)) return false;|  if (false) return false;|FAIL UR2: a new id took one already in use
U12c a new id may be in the agents folder|packages/mindstone-core/src/paths/user-agent-index.ts|  return !found.ok && found.reason === "missing";|  return true;|FAIL UR2: a new id took one already in use
U12d a new id not ua- and lower-case letters and digits|packages/mindstone-core/src/paths/user-agent-index.ts|      if (USER_AGENT_ID.test(candidate) && idIsFree(|      if (idIsFree(|FAIL UR2: a new id that isn't ua-
U13 the agents folder taken through a link|packages/mindstone-core/src/paths/user-agent-index.ts|    if (!lstatSync(agentsDir).isDirectory()) throw new UserAgentStoreError("agents_folder_unsafe");\n    real = realpathSync.native(agentsDir);\n  } catch (error) {\n    if (error instanceof UserAgentStoreError) throw error;\n    throw new UserAgentStoreError("agents_folder_unsafe");\n  }\n  if (real !== join(realpathSync.native(dataDir), "agents")) throw new UserAgentStoreError("agents_folder_unsafe");|    real = realpathSync.native(agentsDir);\n  } catch (error) {\n    if (error instanceof UserAgentStoreError) throw error;\n    throw new UserAgentStoreError("agents_folder_unsafe");\n  }\n  void real;|FAIL UR1: an agents folder that is a link was used
U14 version 1 entries dropped on write|packages/mindstone-core/src/paths/user-agent-index.ts|    const entries = file.version === 1 ? file.agents.map((raw) => carriedFromVersion1(raw, accepted)) : [...file.agents];|    const entries = file.version === 1 ? [] : [...file.agents];|FAIL UR1: a version 1 file was not carried forward
U14b entries the reader leaves out dropped on write|packages/mindstone-core/src/paths/user-agent-index.ts| : [...file.agents];| : file.agents.filter((raw) => accepted.has(String(Object(raw).id)));|FAIL UR1: an entry the reader leaves out was dropped
U14c a version 1 entry carried with Ranked Recall off|packages/mindstone-core/src/paths/user-agent-index.ts|model: null, rankedRecall: true, enabledPersonas|model: null, rankedRecall: false, enabledPersonas|FAIL UR1: the version 1 entry no longer reads as version 1
I5 a version 2 entry carried from version 1 not read|packages/mindstone-core/src/paths/agent.ts|      if (entry.model !== null && !isRecordModelId(entry.model)) return|      if (!isRecordModelId(entry.model)) return|FAIL UR1: the version 1 entry no longer reads as version 1
U28 the index rewritten in place (it keeps the old file's mode)|packages/mindstone-core/src/paths/user-agent-index.ts|    if (write) writeIndexFile(agentsDir, path, draft.entries);|    if (write) writeSync(openSync(path, "w", 0o600), `${JSON.stringify({ version: USER_AGENT_INDEX_VERSION, agents: draft.entries }, null, 2)}\n`);|FAIL UR1: the index is not mode 0600
U29 an index.json link followed|packages/mindstone-core/src/paths/user-agent-index.ts|    if (!isFile) throw new UserAgentStoreError("index_unsafe");\n    fd = openSync(path, constants.O_RDONLY {PIPE} constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK);|    fd = openSync(path, constants.O_RDONLY {PIPE} constants.O_NONBLOCK);|FAIL UR1: an index.json link was written through or replaced
U29b an unknown index version replaced|packages/mindstone-core/src/paths/user-agent-index.ts|(file.version !== 1 && file.version !== 2) {PIPE}{PIPE} |false {PIPE}{PIPE} |FAIL UR1: an unknown version was replaced
U29c an index that isn't JSON replaced|packages/mindstone-core/src/paths/user-agent-index.ts|      } catch {\n        throw new UserAgentStoreError("index_unreadable");\n      }|      } catch {\n        parsed = { version: USER_AGENT_INDEX_VERSION, agents: [] };\n      }|FAIL UR1: text that isn't JSON was replaced
U20 approved memory written through a linked folder|packages/mindstone-core/src/channels/approval-actions.ts|      if (!lstatSync(dir).isDirectory()) throw refuse();|      lstatSync(dir);|FAIL GR8: a proposal through a linked folder
U20b approved memory written through a linked file|packages/mindstone-core/src/channels/approval-actions.ts|constants.O_WRONLY {PIPE} constants.O_CREAT {PIPE} constants.O_NOFOLLOW {PIPE} (options.force ? 0 : constants.O_EXCL)|constants.O_WRONLY {PIPE} constants.O_CREAT {PIPE} (options.force ? 0 : constants.O_EXCL)|FAIL GR8: a proposal onto a linked file
U20c a linked file not counted as there|packages/mindstone-core/src/channels/approval-actions.ts|(options.memoryNoLinks ? lstatExists(target) : existsSync(target))|existsSync(target)|FAIL GR8: a proposal onto a linked file
U20d the owner's approve follows links (and writes 0644)|packages/mindstone-gateway/src/user-api.ts|          memoryNoLinks: true,|          memoryNoLinks: false,|FAIL GR8: approving into the agent's own memory
U34 approved memory written to the install|packages/mindstone-gateway/src/user-api.ts|          memoryDir: owned.paths.memoryDir,|          memoryDir: runtimePathsFromEnv().memoryDir,|FAIL GR8: approving into the agent's own memory
U35 the decision noted in the default store|packages/mindstone-gateway/src/user-api.ts|        }, { paths: owned.paths });|        }, { paths: runtimePathsFromEnv() });|FAIL GR8: the decision is not noted
U36 approved memory not indexed in the agent's store|packages/mindstone-gateway/src/user-api.ts|deps.indexMemoryNow(config, owned.paths);|void owned;|FAIL GR8: the approved memory is not indexed
U17d a request with no user not refused|packages/mindstone-gateway/src/user-api.ts|  if (!caller.ownerKey) return deps.sendJson(res, 400, { ok: false, error: "A User's agents need the user they belong to (x-mindstone-user-id) and their role (x-mindstone-user-role).", code: "user_required" });\n{AND}  const ownerKey = caller.ownerKey;|{AND}  const ownerKey = caller.ownerKey ?? "console:";|FAIL GR2: with no user
U25d a weak etag taken as the etag|packages/mindstone-gateway/src/user-api.ts|  if (!value {PIPE}{PIPE} value === "*" {PIPE}{PIPE} /(^{PIPE},)\s*W\//i.test(value)) return undefined;|  if (!value {PIPE}{PIPE} value === "*") return undefined;|FAIL GR2: a rename with a weak etag
U37 a model no record can keep offered|packages/mindstone-gateway/src/user-api.ts|  for (const model of candidates) if (isRecordModelId(model) && (await available(model))) models.push(model);|  for (const model of candidates) if (await available(model)) models.push(model);|FAIL UR3: a default model an agent's record can't keep
U38 the writer writes a record its reader drops|packages/mindstone-core/src/paths/user-agent-index.ts|    if (probe.agents.length !== 1) return|    if (false) return|FAIL UR2: a record its reader would leave out was written
U5e the cap's upper limit ignored|packages/mindstone-core/src/paths/user-agent-index.ts|value >= 1 && value <= MAX_AGENTS_PER_USER_LIMIT ? value|value >= 1 ? value|FAIL UR4: the cap's upper limit
U29d an index past 8 MiB read|packages/mindstone-core/src/paths/user-agent-index.ts|      if (total > INDEX_MAX_BYTES) throw|      if (false) throw|FAIL UR1: an index past 8 MiB was read
U33d a removal takes an id that isn't a User agent's|packages/mindstone-core/src/paths/user-agent-index.ts|  if (!USER_AGENT_ID.test(id)) return false;|  if (process.env.NEVER_MUT === "1") return false;|FAIL UR2: removing an agent folder took a folder that isn't
U33e a folder that can't be removed is a 500|packages/mindstone-gateway/src/user-api.ts|  try {\n    removeUserAgentFolder(dataDir, agentId);\n  } catch {\n    // Left for the retry (and the doctor names it).\n  }|  removeUserAgentFolder(dataDir, agentId);|FAIL GR6c: a removal whose folder can't be removed
U19g an install proposal visible to a User agent's owner|packages/mindstone-core/src/channels/approval-actions.ts|  if (action.ownerKey === undefined) return ownerKey === undefined {PIPE}{PIPE} !ownerKey.startsWith("console:");|  if (action.ownerKey === undefined) return true;|FAIL UR5: an install proposal is visible
U42 the list shows an agent a turn can't use|packages/mindstone-gateway/src/user-api.ts|    .filter((agent) => callerOwns(caller, agent) && tryPathsForAgent(agent.id, { config }).ok)|    .filter((agent) => callerOwns(caller, agent))|FAIL GR9b: an agent whose folder is a link was listed
U41 the doctor doesn't name a folder with no record|packages/mindstone-core/src/doctor/doctor.ts|      if (unlisted.length) check(|      if (false) check(|FAIL GR11: the doctor
R1 a removal doesn't mark the record removed first|packages/mindstone-gateway/src/user-api.ts|removed: true, removedAt: new Date().toISOString() }|removedAt: new Date().toISOString() }|FAIL GR6c: an agent whose removal hasn't finished is still listed or answers
R2 a removal doesn't wait for work running in the store|packages/mindstone-gateway/src/user-api.ts|    const drained = await deps.drainStore(agentId, REMOVAL_DRAIN_MS);|    const drained = true;|FAIL GR6b: background work running at the removal
R3 work in a removed store still runs|packages/mindstone-gateway/src/store-work.ts|  return userAgentRecord(paths.dataDir, agent.agentId) !== undefined;|  return true;|FAIL GR6b: background work queued before the removal
R4 learning runs outside its store's check|packages/mindstone-gateway/src/memory-learning.ts|        await (this.#deps.inStore ? this.#deps.inStore(turn.paths, run) : run()); // learning job|        await run(); // learning job|FAIL GR6b: background work queued before the removal
R5 learning work not counted as running in its store|packages/mindstone-gateway/src/store-work.ts|  const key = paths ? agentStoreKey(paths) : "default";\n  inFlight.set(key, (inFlight.get(key) ?? 0) + 1);|  const key = paths ? agentStoreKey(paths) : "default";\n  inFlight.set(key, inFlight.get(key) ?? 0);|FAIL GR6b: background work running at the removal
R6 pending proposals left with a removed agent|packages/mindstone-gateway/src/user-api.ts|    if (action.status !== "pending" {PIPE}{PIPE} action.ownerKey !== ownerKey {PIPE}{PIPE} action.agentId !== agentId) continue;|    if (true) continue;|FAIL GR6c: a removed agent's pending proposal was not withdrawn
R7 another User finishes someone's removal|packages/mindstone-gateway/src/user-api.ts|.removing.some((entry) => entry.id === id && entry.ownerKey === ownerKey);|.removing.some((entry) => entry.id === id);|FAIL GR6c: another User finishing someone's removal
R8 the owner's retry doesn't finish a removal|packages/mindstone-gateway/src/user-api.ts|      if (!unfinished) return notFound(id);\n      return finishRemoval(id);|      return notFound(id);|FAIL GR6c: the owner's retry did not finish the removal
N4a the list routes answer 405 without a sentence|packages/mindstone-gateway/src/user-api.ts|return refuse(405, { error: route === "/user/agents" ? "This route takes GET or POST." : "This route takes GET.", code: "method_not_allowed" });|return deps.sendJson(res, 405, { ok: false, error: "GET or POST" });|FAIL GR2: PUT on the agents list
N4b an agent route answers 405 without a sentence|packages/mindstone-gateway/src/user-api.ts|  return refuse(405, { error: "This route takes PATCH or DELETE.", code: "method_not_allowed" }, id);|  return deps.sendJson(res, 405, { ok: false, error: "PATCH or DELETE" });|FAIL GR2: GET on one agent
N4c an approvals route answers 405 without a sentence|packages/mindstone-gateway/src/user-api.ts|  if (approvals) return refuse(405, { error: approvalId ? "This route takes POST." : "This route takes GET.", code: "method_not_allowed" }, id);|  if (approvals) return deps.sendJson(res, 405, { ok: false, error: approvalId ? "POST" : "GET" });|FAIL GR2: GET on a decision
N4d force as text refused without a sentence|packages/mindstone-gateway/src/user-api.ts|return refuse(400, { error: "Force is true or false.", code: "force_invalid", field: "force" }, id);|return refuse(400, { error: "force must be true or false", code: "invalid" }, id);|FAIL GR2: an approve with force as text
N4e a bad note refused without a sentence|packages/mindstone-gateway/src/user-api.ts|return refuse(400, { error: "A note is text of at most 2000 characters.", code: "note_invalid", field: "note" }, id);|return refuse(400, { error: "note must be text of at most 2000 characters", code: "invalid" }, id);|FAIL GR2: a reject with a note that isn't text
H1 a chat completions turn doesn't hold its store|packages/mindstone-gateway/src/index.ts|      if (!holdStoreFor(req, store.paths)) { // hold openai chat completions|      if (process.env.NEVER_MUT === "1" && !holdStoreFor(req, store.paths)) { // hold openai chat completions|FAIL GR6d: a chat completions turn past its owner check
H2 a responses turn doesn't hold its store|packages/mindstone-gateway/src/index.ts|      if (!holdStoreFor(req, store.paths)) { // hold openai responses|      if (process.env.NEVER_MUT === "1" && !holdStoreFor(req, store.paths)) { // hold openai responses|FAIL GR6d: a responses turn past its owner check
H3 a turn's hold never let go|packages/mindstone-gateway/src/index.ts|    }).finally(() => releaseHolds(req));|    }).finally(() => undefined);|FAIL GR6: removing it afterwards
H4 a removal withdraws proposals before the turns end|packages/mindstone-gateway/src/user-api.ts|      const drained = await deps.drainStore(agentId, REMOVAL_DRAIN_MS);\n      const withdrawn = await withdrawProposals(agentId, ownerKey, deps.withWriteLock);|      const withdrawn = await withdrawProposals(agentId, ownerKey, deps.withWriteLock);\n      const drained = await deps.drainStore(agentId, REMOVAL_DRAIN_MS);|FAIL GR6d: a proposal from a turn that ended after the removal
H5 the recall index job outside its store's check|packages/mindstone-gateway/src/index.ts|    .then(() => inLiveStore(paths, async () => {|    .then(() => inLiveStore(undefined, async () => {|FAIL GR6g: a recall index job wrote into a removed agent's folder
H7 the use check job outside its store's check|packages/mindstone-gateway/src/experiential-weighting.ts|        await (this.#deps.inStore ? this.#deps.inStore(this.#pathsOf(turn), job) : job()); // use check job|        await job(); // use check job|FAIL GR6f: the use check's job wrote into a removed agent's folder
H8 the working note job outside its store's check|packages/mindstone-gateway/src/working-note.ts|        await (this.#deps.inStore ? this.#deps.inStore(this.#pathsOf(job), run) : run()); // working note job|        await run(); // working note job|FAIL GR6e: the removal did not wait for the working note's job
S1 an unfinished removal not listed for its owner|packages/mindstone-gateway/src/user-api.ts|    const removing = readUserAgentIndex(paths.dataDir).removing.filter((entry) => entry.ownerKey === ownerKey).map(|    const removing = readUserAgentIndex(paths.dataDir).removing.filter((entry) => entry.ownerKey === "nobody").map(|FAIL GR6c: an unfinished removal is not listed for its owner
S1b someone else's unfinished removal listed|packages/mindstone-gateway/src/user-api.ts|    const removing = readUserAgentIndex(paths.dataDir).removing.filter((entry) => entry.ownerKey === ownerKey).map(|    const removing = readUserAgentIndex(paths.dataDir).removing.filter((entry) => entry.ownerKey !== "nobody").map(|FAIL GR6c: another User's listing shows someone's unfinished removal
S2 an unfinished removal not counted at create|packages/mindstone-core/src/paths/user-agent-index.ts|    const count = owned.length + draft.removing.filter((entry) => entry.ownerKey === input.ownerKey).length;|    const count = owned.length;|FAIL GR6c: an unfinished removal doesn't count toward the cap
S2b an unfinished removal not counted in the options|packages/mindstone-gateway/src/user-api.ts|    const count = index.agents.filter((agent) => agent.ownerKey === ownerKey).length + index.removing.filter((entry) => entry.ownerKey === ownerKey).length;|    const count = index.agents.filter((agent) => agent.ownerKey === ownerKey).length;|FAIL GR6c: the options don't count an unfinished removal
S3 unfinished removals not finished at start|packages/mindstone-gateway/src/index.ts|  if (multiUserEnabled(loadGatewayConfig().config)) finishRemovalsAtStart(|  if (process.env.NEVER_MUT === "1") finishRemovalsAtStart(|FAIL GR12c: the gateway didn't say why the removal was left pending
S3b the start keeps the folder|packages/mindstone-gateway/src/user-api.ts|        finished = removeFolderAndEntry(dataDir, entry.id);|        finished = false;|FAIL GR12b: a restart did not finish an unfinished removal
D2 the doctor passes with the test turn pause set|packages/mindstone-core/src/doctor/doctor.ts|    if (env.MINDSTONE_TEST_TURN_PAUSE_FILE) check(|    if (false) check(|FAIL GR11: the doctor doesn't fail while the test turn pause is set
N3b a failed IDENTITY.md write reported as an unsafe folder|packages/mindstone-gateway/src/user-api.ts|    if (error instanceof UserAgentStoreError && error.code === "identity_unwritable") return refuse(503,|    if (false) return refuse(503,|FAIL GR4b: a failed IDENTITY.md write
S3c a start crashed by an audit log it can't write|packages/mindstone-gateway/src/user-api.ts|      try {\n        audit(dataDir, { action: "user_agent_removal_finishing", agentId: entry.id, ownerKey: entry.ownerKey, atStart: true });\n      } catch {\n        if (!auditFailureLogged) {|      {\n        audit(dataDir, { action: "user_agent_removal_finishing", agentId: entry.id, ownerKey: entry.ownerKey, atStart: true });\n      } if (process.env.NEVER_MUT === "1") {\n        if (!auditFailureLogged) {|FAIL GR12c: the gateway did not start
S3d a removal finished at start without its audit line|packages/mindstone-gateway/src/user-api.ts|        return;\n      }\n      const withdrawn = await withdrawProposals(|      }\n      const withdrawn = await withdrawProposals(|FAIL GR12c: an unfinished removal was finished without its audit line
R9 a removed entry read as a live agent|packages/mindstone-core/src/paths/agent.ts|    if (v2 && entry.removed === true) {|    if (v2 && entry.removed === true && process.env.NEVER_MUT === "1") {|FAIL UR1: an agent marked removed
D3 the gateway doesn't say at start that the test pause is set|packages/mindstone-gateway/src/index.ts|  if (process.env.MINDSTONE_TEST_TURN_PAUSE_FILE) console.warn(|  if (false) console.warn(|FAIL GR11: the gateway doesn't say at start
SG1 unsigned identity headers trusted on the /user routes|packages/mindstone-gateway/src/identity-signature.ts|    if (!consoleIdentityEnforced(config)) {\n      recordForwardedIdentity(req, { state: "unsigned", headers, signatureSent });|    if (!consoleIdentityEnforced(config) {PIPE}{PIPE} (!signatureSent && (req.url ?? "").startsWith("/user/"))) {\n      recordForwardedIdentity(req, { state: "unsigned", headers, signatureSent });|FAIL GR0: unsigned headers
SG1b the signing requirement removed|packages/mindstone-gateway/src/identity-signature.ts|    if (!signatureSent) return refuse("identity_signature_required");|    if (!signatureSent) { recordForwardedIdentity(req, { state: "unsigned", headers, signatureSent }); return undefined; }|FAIL GR0: unsigned headers
SG3 a chat-scope signature accepted on the /user routes|packages/mindstone-gateway/src/identity-signature.ts|  return { chat: turn {PIPE}{PIPE} models, request: !turn };|  return { chat: turn {PIPE}{PIPE} models {PIPE}{PIPE} pathname.startsWith("/user/"), request: !turn };|FAIL GR0: a chat-scope signature
C1 the caller chosen by the raw role header|packages/mindstone-gateway/src/index.ts|    callerOf: (req) => turnCallerOf(forwardedUser(req), roleHeaderSentOf(req)),|    callerOf: (req) => turnCallerOf(forwardedUser(req), req.headers["x-mindstone-user-role"] !== undefined),|FAIL UR6: raw headers with nothing recorded
C2 the gate's role read from the raw header|packages/mindstone-gateway/src/index.ts|    userRoleOf: (req) => forwardedUser(req).userRole,|    userRoleOf: (req) => (typeof req.headers["x-mindstone-user-role"] === "string" ? req.headers["x-mindstone-user-role"] : undefined),|FAIL UR6: raw headers with nothing recorded gave the gate
A546 the install's list of models read as unset|packages/mindstone-gateway/src/user-api.ts|  return modelAllowlist(config);|  return { kind: "unset" };|FAIL GR4: with the install's list
U9f an agent alias in the install's list offered|packages/mindstone-gateway/src/user-api.ts|  const candidates = (allowlist.kind === "list" ? [...allowlist.ids] : fallback ? [fallback] : []).filter((model) => !namesAnAgent(model));|  const candidates = allowlist.kind === "list" ? [...allowlist.ids] : fallback && !namesAnAgent(fallback) ? [fallback] : [];|FAIL UR3: an agent alias in the install's list
U9g a User agent may take a mindstone/ id|packages/mindstone-gateway/src/user-api.ts|  createUserAgent,\n  isAutoRecallEnabled,{AND}.filter((model) => !namesAnAgent(model));{AND}    if (typeof body.model === "string" && namesAnAgent(body.model)) return refuse(422,|  createUserAgent,\n  isAgentModelAlias,\n  isAutoRecallEnabled,{AND}.filter((model) => !isAgentModelAlias(model, config));{AND}    if (process.env.NEVER_MUT === "1" && typeof body.model === "string" && namesAnAgent(body.model)) return refuse(422,|FAIL GR4c: the options offer mindstone/later-agent
U9h a create with a mindstone/ id not refused with its own sentence|packages/mindstone-gateway/src/user-api.ts|    if (typeof body.model === "string" && namesAnAgent(body.model)) return refuse(422,|    if (process.env.NEVER_MUT === "1" && typeof body.model === "string" && namesAnAgent(body.model)) return refuse(422,|FAIL GR4c: creating an agent on mindstone/later-agent
K9 a chat-scope signature accepted on /user/agents/<id> paths|packages/mindstone-gateway/src/identity-signature.ts|  return { chat: turn {PIPE}{PIPE} models, request: !turn };|  return { chat: turn {PIPE}{PIPE} models {PIPE}{PIPE} pathname.startsWith("/user/agents/"), request: !turn };|FAIL GR0: a chat-scope signature (user) on GET /user/agents/options
K9b a chat-scope signature accepted on POST /user/agents|packages/mindstone-gateway/src/identity-signature.ts|  return { chat: turn {PIPE}{PIPE} models, request: !turn };|  return { chat: turn {PIPE}{PIPE} models {PIPE}{PIPE} (method === "POST" && pathname === "/user/agents"), request: !turn };|FAIL GR0: a chat-scope signature (user) on POST /user/agents
K11 a signature that doesn't verify accepted on /user/agents/<id> paths|packages/mindstone-gateway/src/identity-signature.ts|  if (!verified) return { ok: false, code: "identity_signature_invalid" };|  if (!verified && !input.target.startsWith("/user/agents/")) return { ok: false, code: "identity_signature_invalid" };|FAIL GR0: a role header changed after signing (user) on GET /user/agents/options
K16 the model compared without case|packages/mindstone-gateway/src/user-api.ts|    if (typeof body.model !== "string" {PIPE}{PIPE} !choices.models.includes(body.model)) return refuse(|    if (typeof body.model !== "string" {PIPE}{PIPE} !choices.models.map((m) => m.toLowerCase()).includes(body.model.toLowerCase())) return refuse(|FAIL GR4: with the install's list, "STUB/OTHER"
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
[[ ${sweep_bad} -eq 0 ]] || anchors_only || { echo "User agent routes mutation check failed: the parse sweep found ${sweep_bad} problem(s)."; exit 1; }
# The smoke's own exit status survives an early stop: macOS bash 3.2 exits 0 after an unbound-variable error under an
# EXIT trap, so a copy of the smoke with an unset variable read right after its trap must exit non-zero under this bash.
if ! anchors_only; then
python3 - "${PROJECT_ROOT}/scripts/smoke-user-agents-routes.sh" "${WORK}/early-stop-smoke.sh" <<'PY'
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
  echo "User agent routes mutation check failed: the routes smoke exits 0 when it stops early (an unset variable after its trap)."
  exit 1
fi
echo "early-stop self-test: the routes smoke exits non-zero when it stops early"
fi
anchors_only || echo "parse sweep: $(printf '%s\n' "${MUTANTS}" | grep -c '|') mutants, each found once"
if [[ "${MUTANT_SWEEP_ONLY:-}" == "1" ]]; then REACHED_END=1; exit 0; fi

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# CASE_ONLY mutants (U33h: a removal that looks its folder up only after the link branch) are only observable where a
# folder name's case doesn't matter: on a case-sensitive filesystem `ua-casedlink1` and `UA-CASEDLINK1` are different
# entries, so UR2's case can't reach the check. There each is reported not applicable, left out of the count and never
# counted as killed; on a case-insensitive filesystem each must be killed by name. U33f and U33g are killed on every
# disk, by UR2's check of the lookup's rule on a listing alone. The smoke's folders are under TMPDIR, as this probe is:
# `ua-x` is made, and the disk is case-insensitive when `UA-X` then exists (a Linux casefold folder included).
# FOLD_ONLY mutants (U33i: the folder lookup doesn't ask the disk when no entry has the exact name) are only observable
# where the disk folds "ß" to "ss" (macOS APFS and Linux casefold do; ASCII case alone isn't enough): UR2's fold cases
# are refused there by the disk alone, and the mutant is killed by what the store then reads and writes in the other
# folder. The probe makes `ua-ß1` and checks for `ua-ss1`, as UR2's own probe does.
# SENSITIVE_ONLY mutants (U39b: a failed create's cleanup goes through the exact-name lookup) are only observable where
# a folder name's case matters: only there can an entry of another case sit beside the new folder, which is what makes
# the lookup refuse the cleanup. Where case doesn't matter the two are one folder, so the lookup takes it.
CASE_ONLY=" U33h "
FOLD_ONLY=" U33i "
SENSITIVE_ONLY=" U39b "
mkdir "${WORK}/ua-x"
CASE_INSENSITIVE=0
[[ -e "${WORK}/UA-X" ]] && CASE_INSENSITIVE=1
rmdir "${WORK}/ua-x"
# "ua-" "ß" "1", the ß as its UTF-8 bytes.
SHARP_S_NAME="ua-$(printf '\303\237')1"
mkdir "${WORK}/${SHARP_S_NAME}"
FOLDS_SS=0
[[ -e "${WORK}/ua-ss1" ]] && FOLDS_SS=1
rmdir "${WORK}/${SHARP_S_NAME}"
not_applicable=()
killed=0
ran=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  if ! anchors_only && [[ "${CASE_ONLY}" == *" ${name%% *} "* && "${CASE_INSENSITIVE}" -eq 0 ]]; then
    not_applicable+=("${name%% *}")
    echo "NOT APPLICABLE: ${name%% *} on a case-sensitive filesystem (folder names that differ only in case are different folders here)"
    continue
  fi
  if ! anchors_only && [[ "${FOLD_ONLY}" == *" ${name%% *} "* && "${FOLDS_SS}" -eq 0 ]]; then
    not_applicable+=("${name%% *}")
    echo "NOT APPLICABLE: ${name%% *} on a filesystem that doesn't fold \"ß\" to \"ss\" (the two are different folders here)"
    continue
  fi
  if ! anchors_only && [[ "${SENSITIVE_ONLY}" == *" ${name%% *} "* && "${CASE_INSENSITIVE}" -eq 1 ]]; then
    not_applicable+=("${name%% *}")
    echo "NOT APPLICABLE: ${name%% *} on a case-insensitive filesystem (an entry of another case can't sit beside the folder here)"
    continue
  fi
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
    echo "killed: ${name} [$(grep -oE '^FAIL (UR|GR)[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
# anchors_finish exits; the EXIT trap above counts a run that stopped before REACHED_END as a failure.
if anchors_only; then REACHED_END=1; anchors_finish user-agents-routes "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agent routes mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
REACHED_END=1
echo "User agent routes mutation check passed: all ${killed} mutants killed.${not_applicable[0]:+ Not applicable here: ${not_applicable[*]}.}"
