#!/usr/bin/env bash
# Mutation check for a User's own agents through /user/agents (#391, MSA-2 part b): each refusal and check is turned off
# in a copy of the tree, the copy is built, and scripts/smoke-user-agents-routes.sh must fail on the check named for that mutant (its first FAIL line must contain the
# mutant's expected text). A mutant that leaves the smoke green, or that fails some other check first, fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+130), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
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
# kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
#
# Not here, with reasons (each is defense in depth behind a check that is mutated here, and stays):
# - the agents folder's realpath check alone: an agents folder that is a link is refused by its lstat first; the
#   realpath check catches a folder of another case on a case-insensitive disk. U13 turns both off at once.
# - a new agent's folder made without `recursive` and checked by realpath after mkdir, and its IDENTITY.md and USER.md
#   opened with O_EXCL and O_NOFOLLOW: the id is only used when nothing of that name is in the agents folder (U12c), so
#   these only matter in a race with another writer to the host's data folder.
# - the index read with O_NOFOLLOW: the lstat before it refuses a link first. U29 turns both off at once.
# - the approved memory folder's realpath check: each folder on the way is refused when it is a link (U20), so the
#   realpath check only catches a link swapped in between two system calls.
# - removing a half-made agent's folder when a later step fails: no step after mkdir fails in this smoke.
# - the cap and the write in one synchronous section under the index lock: there is no await between them, so no
#   single edit moves the cap "outside the lock"; U6 removes the lock itself (another process holding it).
# - the PATCH and DELETE lookups under the lock by id only: ownership was checked just before (U2, U3), and an id is
#   never given to another owner.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
U16 the routes with Users' agents off|packages/mindstone-gateway/src/user-api.ts|  if (!multiUserEnabled(config)) return deps.sendJson(res, 404, NOT_FOUND);|  if (false) return deps.sendJson(res, 404, NOT_FOUND);|FAIL GR2: with Users' agents off
U17 the routes without the admin credential|packages/mindstone-gateway/src/user-api.ts|  if (!gate.allowed) return deps.sendJson(res, gate.status, { ok: false, error: gate.error });|  if (false) return deps.sendJson(res, gate.status, { ok: false, error: gate.error });|FAIL GR2: without the admin credential
U17b a request with no user gets an owner|packages/mindstone-gateway/src/index.ts|    callerOf: (req) => turnCallerOf(forwardedUser(req), req.headers["x-mindstone-user-role"] !== undefined),|    callerOf: (req) => turnCallerOf({ ...forwardedUser(req), userId: forwardedUser(req).userId ?? "anyone" }, true),|FAIL GR2: with no user
U17c the owner key read untrimmed|packages/mindstone-gateway/src/index.ts|    callerOf: (req) => turnCallerOf(forwardedUser(req), req.headers["x-mindstone-user-role"] !== undefined),|    callerOf: (req) => turnCallerOf({ ...forwardedUser(req), userId: String(req.headers["x-mindstone-user-id"] ?? "") {PIPE}{PIPE} undefined }, req.headers["x-mindstone-user-role"] !== undefined),|FAIL GR2: a padded user id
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
U18 the 404 body says the agent exists|packages/mindstone-gateway/src/user-api.ts|    deps.sendJson(res, 404, deps.agentUnavailableBody);|    deps.sendJson(res, 404, readUserAgentIndex(paths.dataDir).agents.some((agent) => agent.id === agentId) ? { ...(deps.agentUnavailableBody as object), exists: true } : deps.agentUnavailableBody);|FAIL GR2: User 2 renaming User 1's agent
U4 the owner taken from the body|packages/mindstone-gateway/src/user-api.ts|        ownerKey,\n        name: (body.name as string).trim(),|        ownerKey: typeof body.ownerKey === "string" ? body.ownerKey : ownerKey,\n        name: (body.name as string).trim(),|FAIL GR2: an owner key in the body was used
U5 the cap dropped|packages/mindstone-core/src/paths/user-agent-index.ts|    if (owned.length >= input.maxPerOwner) return|    if (false) return|FAIL GR3: a sixth agent
U5b the cap not read from the config|packages/mindstone-gateway/src/user-api.ts|        maxPerOwner: maxAgentsPerUser(config),|        maxPerOwner: 5,|FAIL GR3: multiUser.maxAgentsPerUser 2
U5c the cap setting ignored|packages/mindstone-core/src/paths/user-agent-index.ts|  return typeof value === "number" && Number.isInteger(value) && value >= 1 && value <= MAX_AGENTS_PER_USER_LIMIT ? value : DEFAULT_MAX_AGENTS_PER_USER;|  return DEFAULT_MAX_AGENTS_PER_USER;|FAIL UR4: the cap is not
U5d the cap setting not validated|packages/mindstone-core/src/wizard/config.ts|    if (maxAgents !== undefined && (|    if (false && (|FAIL UR4: multiUser.maxAgentsPerUser
U6 the index written without its lock|packages/mindstone-core/src/paths/user-agent-index.ts|  return withFileLock(`${path}.lock`, "the agent index", () => {|  return ((_lock: string, _what: string, body: () => T) => body())(`${path}.lock`, "the agent index", () => {|FAIL GR3: a create while another holds the index lock
U21 a name taken by the owner accepted|packages/mindstone-core/src/paths/user-agent-index.ts|    if (owned.some((agent) => userAgentNameKey(agent.name) === userAgentNameKey(input.name))) return|    if (false) return|FAIL GR2: a name taken in another case
U21b names compared in one case only|packages/mindstone-core/src/paths/user-agent-index.ts|  return name.trim().normalize("NFKC").toLowerCase();|  return name.trim();|FAIL GR2: a name taken in another case
U21c a rename to a taken name accepted|packages/mindstone-gateway/src/user-api.ts|        if (name !== current.name && draft.agents.some(|        if (false && draft.agents.some(|FAIL GR2: a rename to another agent's name
U7 a model outside the choices accepted|packages/mindstone-gateway/src/user-api.ts|    if (typeof body.model !== "string" {PIPE}{PIPE} !choices.models.includes(body.model)) return refuse(422,|    if (typeof body.model !== "string") return refuse(422,|FAIL GR4: a model outside the choices
U8 a list that can't be read allows the default|packages/mindstone-gateway/src/user-api.ts|  if (allowlist.kind === "invalid") return { ok: false, code: "model_list_invalid", error: MODEL_LIST_INVALID_TEXT };|  if (false) return { ok: false, code: "model_list_invalid", error: MODEL_LIST_INVALID_TEXT };|FAIL UR3: a list that can't be read
U9 with no list, any model accepted|packages/mindstone-gateway/src/user-api.ts|!choices.models.includes(body.model)) return refuse(422,|!(installModelAllowlist(config).kind === "unset" {PIPE}{PIPE} choices.models.includes(body.model))) return refuse(422,|FAIL GR4: a model outside the choices
U9b no model offered reads as choices|packages/mindstone-gateway/src/user-api.ts|  return models.length ? { ok: true, models } : { ok: false, code: "no_models", error: NO_MODELS_TEXT };|  return { ok: true, models };|FAIL UR3: no routing.defaultModel
U9c an agent alias offered as a model|packages/mindstone-gateway/src/user-api.ts|: fallback && !isAgentModelAlias(fallback, config) ? [fallback] : [];|: fallback ? [fallback] : [];|FAIL UR3: an agent alias as the default
U9d a model the install can't run offered|packages/mindstone-gateway/src/user-api.ts|  for (const model of candidates) if (await available(model)) models.push(model);|  for (const model of candidates) models.push(model);|FAIL UR3: a list's choices
U9e the creation refusal with no model dropped|packages/mindstone-gateway/src/user-api.ts|    if (!choices.ok) return refuse(503, { error: choices.error, code: choices.code, field: "model" });|    if (!choices.ok) return refuse(422, { error: modelNotAllowedText([]), code: "model_not_allowed", field: "model" });|FAIL GR4: no default model and no list
U10 the model changed by PATCH not refused|packages/mindstone-gateway/src/user-api.ts|    if (Object.hasOwn(body, "model")) return refuse(403,|    if (false) return refuse(403,|FAIL GR4: changing the model
U10b confirmModelChange from a User not refused|packages/mindstone-gateway/src/user-api.ts|    if (Object.hasOwn(body, "confirmModelChange")) return refuse(403,|    if (false) return refuse(403,|FAIL GR4: confirmModelChange
U11 Ranked Recall at creation not from memory.autoRecall|packages/mindstone-gateway/src/user-api.ts|        rankedRecall: typeof body.rankedRecall === "boolean" ? body.rankedRecall : isAutoRecallEnabled(config),|        rankedRecall: typeof body.rankedRecall === "boolean" ? body.rankedRecall : true,|FAIL GR1: Ranked Recall at creation
U11b the form's Ranked Recall default not from memory.autoRecall|packages/mindstone-gateway/src/user-api.ts|      rankedRecallDefault: isAutoRecallEnabled(config),|      rankedRecallDefault: true,|FAIL GR1: Ranked Recall at creation
U22 Ranked Recall as text at creation|packages/mindstone-gateway/src/user-api.ts|    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" });|    if (false) return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" });|FAIL GR2: Ranked Recall as text
U22b Ranked Recall as a number in a PATCH|packages/mindstone-gateway/src/user-api.ts|    if (body.rankedRecall !== undefined && typeof body.rankedRecall !== "boolean") return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" }, id);|    if (false) return refuse(422, { error: "Ranked Recall is on or off (true or false).", code: "ranked_recall_invalid", field: "rankedRecall" }, id);|FAIL GR2: Ranked Recall as a number
U23 a name not checked at creation|packages/mindstone-gateway/src/user-api.ts|    if (nameProblem) return refuse(422,|    if (false) return refuse(422,|FAIL GR2: an empty name
U23b a name with a line break or hidden characters|packages/mindstone-gateway/src/user-api.ts|  if (NAME_REFUSED.test(value)) return|  if (false) return|FAIL UR4: the name
U23c a long name|packages/mindstone-gateway/src/user-api.ts|  if (length > USER_AGENT_NAME_MAX_CHARS) return|  if (false) return|FAIL UR4: the name
U23d a name not checked in a PATCH|packages/mindstone-gateway/src/user-api.ts|      if (problem) return refuse(422, { error: problem, code: "name_invalid", field: "name" }, id);|      if (false) return refuse(422, { error: problem, code: "name_invalid", field: "name" }, id);|FAIL GR2: a rename with a line break
U24 a purpose not checked at creation|packages/mindstone-gateway/src/user-api.ts|    if (purposeProblem) return refuse(422,|    if (false) return refuse(422,|FAIL GR2: a purpose with a line break
U24b a purpose not checked in a PATCH|packages/mindstone-gateway/src/user-api.ts|      if (problem) return refuse(422, { error: `The purpose ${problem}.`,|      if (false) return refuse(422, { error: `The purpose ${problem}.`,|FAIL GR2: a purpose change
U25 a PATCH with no etag|packages/mindstone-gateway/src/user-api.ts|    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (body.name !== undefined) {|    if (false) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (body.name !== undefined) {|FAIL GR2: a rename with no etag
U25b a DELETE with no etag|packages/mindstone-gateway/src/user-api.ts|    if (!ifMatch) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (deps.storeBusy(id))|    if (false) return refuse(428, { error: "Send the etag read with the agent (If-Match).", code: "etag_required" }, id);\n    if (deps.storeBusy(id))|FAIL GR2: a removal with no etag
U25c If-Match * taken as an etag|packages/mindstone-gateway/src/user-api.ts|  if (!value {PIPE}{PIPE} value === "*" {PIPE}{PIPE} /(^{PIPE},)\s*W\//i.test(value)) return undefined;|  if (!value) return undefined;|FAIL GR2: a rename with If-Match *
U26 a PATCH with an old etag|packages/mindstone-gateway/src/user-api.ts|        if (userAgentEtag(current) !== ifMatch) return { result: { kind: "stale" as const }, write: false };|        if (false) return { result: { kind: "stale" as const }, write: false };|FAIL GR2: a rename with an old etag
U26b a DELETE with an old etag|packages/mindstone-gateway/src/user-api.ts|        if (userAgentEtag(current) !== ifMatch) return { result: "stale" as const, write: false };|        if (false) return { result: "stale" as const, write: false };|FAIL GR2: a removal with an old etag
U27 a PATCH with nothing to change|packages/mindstone-gateway/src/user-api.ts|    if (body.name === undefined && body.purpose === undefined && body.rankedRecall === undefined) return|    if (false) return|FAIL GR2: a rename with nothing to change
U15 an agent removed while it answers|packages/mindstone-gateway/src/user-api.ts|    if (deps.storeBusy(id)) return refuse(409,|    if (false) return refuse(409,|FAIL GR6: removing an agent while it answers
U15b the running check asks by session key|packages/mindstone-gateway/src/index.ts|    storeBusy: (storeKey) => runManager.listActive(undefined, storeKey).length > 0,|    storeBusy: (storeKey) => runManager.listActive(storeKey).length > 0,|FAIL GR6: removing an agent while it answers
U31 the IDENTITY.md title not renamed|packages/mindstone-gateway/src/user-api.ts|    if (outcome.fields.includes("name")) {|    if (false) {|FAIL GR1: IDENTITY.md's title
U32 the record kept on removal|packages/mindstone-gateway/src/user-api.ts|        draft.entries = draft.entries.filter((entry) => (entry as { id?: unknown } {PIPE} null)?.id !== id);|        draft.entries = [...draft.entries];|FAIL GR1: Writer's folder or record
U33 the folder kept on removal|packages/mindstone-gateway/src/user-api.ts|    const folderRemoved = removeUserAgentFolder(paths.dataDir, id);|    const folderRemoved = false;|FAIL GR1: Writer's folder or record
U33b a removal follows a link in the agent's place|packages/mindstone-core/src/paths/user-agent-index.ts|  if (!stat.isDirectory()) {\n    unlinkSync(agentRoot);\n    return true;\n  }|  if (!stat.isDirectory()) return false;|FAIL UR2: removing an agent folder that is a link
U33c a removal takes a folder of another case|packages/mindstone-core/src/paths/user-agent-index.ts|    if (realpathSync.native(agentRoot) !== join(realpathSync.native(agentsDir), id)) return false;\n  } catch {\n    return false;\n  }\n  rmSync|    if (process.env.NEVER_MUT === "1") return false;\n  } catch {\n    return false;\n  }\n  rmSync|FAIL UR2: removing an agent folder removed a folder of another case
U12 a new id may be a config agent id|packages/mindstone-core/src/paths/user-agent-index.ts|  if (configAgentIds.some((key) => key.toLowerCase() === id)) return false;|  if (false) return false;|FAIL UR2: a new id took one already in use
U12b a new id may be in the index|packages/mindstone-core/src/paths/user-agent-index.ts|  if (inIndex.has(id)) return false;|  if (false) return false;|FAIL UR2: a new id took one already in use
U12c a new id may be in the agents folder|packages/mindstone-core/src/paths/user-agent-index.ts|  return !readdirSync(agentsDir).some((name) => name.toLowerCase() === id);|  return true;|FAIL UR2: a new id took one already in use
U12d a new id not ua- and lower-case letters and digits|packages/mindstone-core/src/paths/user-agent-index.ts|      if (USER_AGENT_ID.test(candidate) && idIsFree(|      if (idIsFree(|FAIL UR2: a new id took one
U13 the agents folder taken through a link|packages/mindstone-core/src/paths/user-agent-index.ts|    if (!lstatSync(agentsDir).isDirectory()) throw new UserAgentStoreError("agents_folder_unsafe");\n    real = realpathSync.native(agentsDir);\n  } catch (error) {\n    if (error instanceof UserAgentStoreError) throw error;\n    throw new UserAgentStoreError("agents_folder_unsafe");\n  }\n  if (real !== join(realpathSync.native(dataDir), "agents")) throw new UserAgentStoreError("agents_folder_unsafe");|    real = realpathSync.native(agentsDir);\n  } catch (error) {\n    if (error instanceof UserAgentStoreError) throw error;\n    throw new UserAgentStoreError("agents_folder_unsafe");\n  }\n  void real;|FAIL UR1: an agents folder that is a link was used
U14 version 1 entries dropped on write|packages/mindstone-core/src/paths/user-agent-index.ts|    const entries = file.version === 1 ? file.agents.map((raw) => carriedFromVersion1(raw, accepted)) : [...file.agents];|    const entries = file.version === 1 ? [] : [...file.agents];|FAIL UR1: a version 1 file was not carried forward
U14b entries the reader leaves out dropped on write|packages/mindstone-core/src/paths/user-agent-index.ts| : [...file.agents];| : file.agents.filter((raw) => accepted.has(String((raw as { id?: unknown } {PIPE} null)?.id)));|FAIL UR1: an entry the reader leaves out was dropped
U14c a version 1 entry carried with Ranked Recall off|packages/mindstone-core/src/paths/user-agent-index.ts|model: null, rankedRecall: true, enabledPersonas|model: null, rankedRecall: false, enabledPersonas|FAIL UR1: the version 1 entry no longer reads as version 1
I5 a version 2 entry carried from version 1 not read|packages/mindstone-core/src/paths/agent.ts|      if (entry.model !== null && (typeof entry.model|      if ((typeof entry.model|FAIL UR1: the version 1 entry no longer reads as version 1
U28 the index rewritten in place|packages/mindstone-core/src/paths/user-agent-index.ts|    if (write) writeIndexFile(agentsDir, path, draft.entries);|    if (write) writeSync(openSync(path, "w", 0o600), `${JSON.stringify({ version: USER_AGENT_INDEX_VERSION, agents: draft.entries }, null, 2)}\n`);|FAIL UR1: the index was rewritten in place
U29 an index.json link followed|packages/mindstone-core/src/paths/user-agent-index.ts|  if (!isFile) throw new UserAgentStoreError("index_unsafe");\n  let fd: number;\n  try {\n    fd = openSync(path, constants.O_RDONLY {PIPE} constants.O_NOFOLLOW {PIPE} constants.O_NONBLOCK);|  void isFile;\n  let fd: number;\n  try {\n    fd = openSync(path, constants.O_RDONLY {PIPE} constants.O_NONBLOCK);|FAIL UR1: an index.json link was written through or replaced
U29b an unknown index version replaced|packages/mindstone-core/src/paths/user-agent-index.ts|(file.version !== 1 && file.version !== 2) {PIPE}{PIPE} |false {PIPE}{PIPE} |FAIL UR1: an unknown version was replaced
U29c an index that isn't JSON replaced|packages/mindstone-core/src/paths/user-agent-index.ts|      } catch {\n        throw new UserAgentStoreError("index_unreadable");\n      }|      } catch {\n        parsed = { version: USER_AGENT_INDEX_VERSION, agents: [] };\n      }|FAIL UR1: text that isn't JSON was replaced
U20 approved memory written through a linked folder|packages/mindstone-core/src/channels/approval-actions.ts|      if (!lstatSync(dir).isDirectory()) throw refuse();|      lstatSync(dir);|FAIL GR8: a proposal through a linked folder
U20b approved memory written through a linked file|packages/mindstone-core/src/channels/approval-actions.ts|constants.O_WRONLY {PIPE} constants.O_CREAT {PIPE} constants.O_NOFOLLOW {PIPE} (options.force ? 0 : constants.O_EXCL)|constants.O_WRONLY {PIPE} constants.O_CREAT {PIPE} (options.force ? 0 : constants.O_EXCL)|FAIL GR8: a proposal onto a linked file
U20c a linked file not counted as there|packages/mindstone-core/src/channels/approval-actions.ts|(options.memoryNoLinks ? lstatExists(target) : existsSync(target))|existsSync(target)|FAIL GR8: a proposal onto a linked file
U20d the owner's approve follows links|packages/mindstone-gateway/src/user-api.ts|          memoryNoLinks: true,|          memoryNoLinks: false,|FAIL GR8: a proposal through a linked folder
U34 approved memory written to the install|packages/mindstone-gateway/src/user-api.ts|          memoryDir: owned.paths.memoryDir,|          memoryDir: runtimePathsFromEnv().memoryDir,|FAIL GR8: approving into the agent's own memory
U35 the decision noted in the default store|packages/mindstone-gateway/src/user-api.ts|        }, { paths: owned.paths });|        }, { paths: runtimePathsFromEnv() });|FAIL GR8: the decision is not noted
U36 approved memory not indexed in the agent's store|packages/mindstone-gateway/src/user-api.ts|deps.indexMemoryNow(config, owned.paths);|void owned;|FAIL GR8: the approved memory is not indexed
EOT

# The parse sweep, before anything is built: every mutant's text is found exactly once in the working tree, each has
# an expected failure, and no name is used twice. A mutant that fails here (or later doesn't build, or isn't in the
# build) is never counted as killed.
sweep_bad=0
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  if ! python3 -c '
import sys
path, find = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|")
n = open(path).read().count(find)
sys.exit(0 if n == 1 else "found %d times" % n)
' "${PROJECT_ROOT}/${file}" "${find}"; then echo "SWEEP: ${name}: its text is not found exactly once in ${file}"; sweep_bad=$((sweep_bad + 1)); fi
  [[ -n "${expect}" ]] || { echo "SWEEP: ${name}: no expected failure"; sweep_bad=$((sweep_bad + 1)); }
done <<<"${MUTANTS}"
dupes="$(printf '%s\n' "${MUTANTS}" | awk -F'|' 'NF > 1 { split($1, w, " "); print w[1] }' | sort | uniq -d)"
[[ -z "${dupes}" ]] || { echo "SWEEP: mutant names used twice: ${dupes}"; sweep_bad=$((sweep_bad + 1)); }
[[ ${sweep_bad} -eq 0 ]] || { echo "User agent routes mutation check failed: the parse sweep found ${sweep_bad} problem(s)."; exit 1; }
echo "parse sweep: $(printf '%s\n' "${MUTANTS}" | grep -c '|') mutants, each found once"
[[ "${MUTANT_SWEEP_ONLY:-}" == "1" ]] && exit 0

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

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
    echo "killed: ${name} [$(grep -oE '^FAIL (UR|GR)[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agent routes mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agent routes mutation check passed: all ${killed} mutants killed."
