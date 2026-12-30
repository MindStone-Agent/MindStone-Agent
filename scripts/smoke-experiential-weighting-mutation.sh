#!/usr/bin/env bash
# Mutation check for experiential weighting (#188, #199 part 1): each guard is turned off in a copy of the tree, the
# copy is built, and scripts/smoke-experiential-weighting.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+82), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-weighting-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Experiential weighting mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-experiential-weighting.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Experiential weighting smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
OR instead of AND (one certain yes is a use)|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if ((used.certain && used.value === true) {PIPE}{PIPE} (depended.certain && depended.value === true)) return "used";
uncertain answers counted|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if (used.value === true && depended.value === true) return "used";
use cap removed (reads and the decision)|packages/mindstone-core/src/memory/experiential-weights.ts|  const cap = useCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|  const cap = useCapKey(input.conversationKey, now);\n  if (false) return
use cap removed (memory_feedback)|packages/mindstone-core/src/memory/experiential-weights.ts|preventedCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|preventedCapKey(input.conversationKey, now);\n  if (false) return
manual search reweighted|packages/mindstone-core/src/memory/search-tool.ts|import { logRecallUsage } from "./recall-usage.js";{AND}      timeZone,\n    },\n  });{AND}  const raw = await provider.search({|import { logRecallUsage } from "./recall-usage.js";\nimport { rankMemoryHitsWithScri as mutantRank } from "./scri-ranking.js";\nimport { overlayExperientialFields as mutantOverlay } from "./experiential-weights.js";\nconst mutantReweight = (h: MemoryHit[]) => mutantRank(mutantOverlay(h)).hits;{AND}      timeZone,\n    },\n  }));{AND}  const raw = mutantReweight(await provider.search({
owner rule removed (anyone may weight a chat-derived memory)|packages/mindstone-core/src/memory/experiential-weights.ts|  return callerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === callerKey;|  return true;
the use check on by default|packages/mindstone-core/src/memory/experiential-weighting.ts|  return config?.memory?.experientialWeighting?.enabled === true;|  return config?.memory?.experientialWeighting?.enabled !== false;
memory_feedback offered on any owner turn (trusted-turn gate removed)|packages/mindstone-gateway/src/experiential-weighting.ts|  if (!agentSaveTurnTrusted(turn)) return [];|  void agentSaveTurnTrusted;
auto-recall ignores the live fields (overlay removed)|packages/mindstone-core/src/memory/recall.ts|input.weights === false ? thresholdHits : overlayExperientialFields(thresholdHits, input.paths ? { paths: input.paths } : {})|input.weights === false ? thresholdHits : thresholdHits
the body is rewritten with the front matter|packages/mindstone-core/src/memory/experiential-weights.ts|  return `${bom}${text.slice(0, openLen)}${joined}${rest}`;|  return `${bom}${text.slice(0, openLen)}${joined}${rest.replace(/\s+$/, "")}`;
recency ignores last_applied|packages/mindstone-core/src/memory/scri-ranking.ts|(lastApplied && lastApplied !== "null" ? lastApplied : undefined) ?? stringValue(hit.timestamp)|stringValue(hit.timestamp) ?? (lastApplied && lastApplied !== "null" ? lastApplied : undefined)
a memory read is not counted|packages/mindstone-gateway/src/memory-tools.ts|      if (details?.found === true && typeof details.id === "string") {|      if (details?.found === false && typeof details.id === "string") {
the learned listing shows every admin's memories|packages/mindstone-gateway/src/agent-data-routes.ts|      else if (viewerKey !== undefined && owner === viewerKey) ownerOf.set(id, "you");\n      else return false;|      else ownerOf.set(id, "you");
GET /admin/memory/weights without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|  if (!memory {PIPE}{PIPE} !mayManage(store, memory, input.viewerKey)) {\n    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };|  if (!memory) {\n    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };
POST /admin/memory/settings without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!memory {PIPE}{PIPE} !mayManage(store, memory, input.viewerKey)) {\n      return refused(404|    if (!memory) {\n      return refused(404
memory_feedback refusal names another person's memory differently|packages/mindstone-gateway/src/experiential-weighting.ts|      if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, ownerKey)) return refuse("unknown_memory");|      if (!memory) return refuse("unknown_memory");\n      if (!mayWeighMemory(memory, ownerKey)) return refuse("bad_id");
the use check on is free (isBool)|packages/mindstone-gateway/src/admin-api.ts|{ pattern: "memory.experientialWeighting.enabled", value: optInOffOrUnchanged },|{ pattern: "memory.experientialWeighting.enabled", value: isBool },
the read-use rule ignores readCounts false|packages/mindstone-gateway/src/experiential-weighting.ts|  return config?.memory?.experientialWeighting?.readCounts !== false;|  return true;
a non-owner transcript is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|source.kind !== "transcript" {PIPE}{PIPE} source.metadata.audience === "non_owner"|source.kind !== "transcript"
the memory index (MEMORY.md) is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|      if (realPath === indexReal) return undefined;\n|      void indexReal;\n
the when-to-use line is not in the prompt|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  memory_feedback:\n|  memory_feedback_off:\n
S1: the line ending decided from the whole file (a second block on a mixed file)|packages/mindstone-core/src/memory/experiential-weights.ts|  const opening = /^---({AND}  if (!opening) {|  const wholeEol = text.includes(String.fromCharCode(13, 10)) ? String.fromCharCode(13, 10) : String.fromCharCode(10);\n  const opening0 = /^---({AND}  const opening = text.startsWith("---" + wholeEol) ? ["---" + wholeEol, wholeEol] : null;\n  void opening0;\n  if (!opening) {
an unclosed front matter is prepended to|packages/mindstone-core/src/memory/experiential-weights.ts|  if (closeNl === -1) throw new ExperientialStoreError("the file opens a front matter it never closes; edit it by hand");|  if (closeNl === -1) return `${bom}---${eol}hits: 0${eol}---${eol}${eol}${text}`;
only four block forms refused|packages/mindstone-core/src/memory/experiential-weights.ts|const BLOCK_SCALAR = /^[{PIPE}>][-+0-9]*\s*(#.*)?$/;|const BLOCK_SCALAR = /^(\{PIPE}{PIPE}\{PIPE}-{PIPE}>{PIPE}>-)$/;
a delegated child counts in its own conversation|packages/mindstone-core/src/memory/experiential-weights.ts|  return at >= 0 ? sessionKey.slice(0, at) : sessionKey;|  return at >= 0 ? sessionKey : sessionKey;
memory_feedback takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}  const ownerKey = deps.callerKey;|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}  const ownerKey = memoryOwnerKeyOfSession(turn.sessionKey) ?? deps.callerKey;
a read takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, input.callerKey)) return "not_weightable";|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, memoryOwnerKeyOfSession(input.sessionKey) ?? input.callerKey)) return "not_weightable";
undo without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|return owner === INSTALL_OWNER_KEY {PIPE}{PIPE} owner === undoViewer; } });|return owner !== undoViewer {PIPE}{PIPE} owner === undoViewer; } });
the install's learned memories hidden from the admins|packages/mindstone-gateway/src/agent-data-routes.ts|      if (owner === INSTALL_OWNER_KEY) ownerOf.set(id, "install");|      if (owner === "-") ownerOf.set(id, "install");
an install memory not manageable by every admin|packages/mindstone-core/src/memory/experiential-weights.ts|  if (memory.ownerKey === INSTALL_OWNER_KEY) return true;\n|  void INSTALL_OWNER_KEY;\n
a symlinked file is weighable (no lstat)|packages/mindstone-core/src/memory/experiential-weights.ts|      try { if (!lstatSync(path).isFile()) return undefined; } catch { return undefined; }|      void lstatSync;
a file in a symlinked folder outside the store is weighable (no real-path containment)|packages/mindstone-core/src/memory/experiential-weights.ts|      if (!realPath {PIPE}{PIPE} (!inside(realPath, memoryRoot) && !inside(realPath, journalRoot))) return undefined;|      if (!realPath) return undefined;\n      void inside; void memoryRoot; void journalRoot;
the writer writes through a link|packages/mindstone-core/src/memory/experiential-weights.ts|    if (linkStat.isSymbolicLink()) throw|    if (linkStat.isSymbolicLink() && false) throw
old cap keys never pruned|packages/mindstone-core/src/memory/experiential-weights.ts|  if (!entry.caps) return;\n  const oldest|  if (!entry.caps {PIPE}{PIPE} CAP_KEEP_DAYS > 0) return;\n  const oldest
empty sidecar entries never dropped|packages/mindstone-core/src/memory/experiential-weights.ts|    if (!entry.fields && !entry.caps && !entry.lastRecalled) delete state.memories[id];|    void id;
old last recalls never dropped|packages/mindstone-core/src/memory/experiential-weights.ts|    if (entry.lastRecalled && !(Date.parse|    if (LAST_RECALLED_KEEP_DAYS < 0 && entry.lastRecalled && !(Date.parse
memory_feedback offered with the agent's saves off|packages/mindstone-gateway/src/experiential-weighting.ts|  if (config?.memory?.agentSaves?.enabled === false) return [];\n|  void config?.memory?.agentSaves;\n
memory_feedback per-turn cap removed|packages/mindstone-gateway/src/experiential-weighting.ts|      if (calls > MEMORY_FEEDBACK_MAX_PER_TURN) return refuse("over_cap");|      if (calls > MEMORY_FEEDBACK_MAX_PER_TURN && false) return refuse("over_cap");
the weights views show the turn id|packages/mindstone-gateway/src/agent-data-routes.ts|function weightChangeView(entry: { ts: string; source: string; changes: Record<string, unknown>; reason?: string }): Record<string, unknown> {{AND}  return { at: entry.ts, source: entry.source, changes: entry.changes, ...(entry.reason|function weightChangeView(entry: { ts: string; source: string; changes: Record<string, unknown>; reason?: string; turnId?: string }): Record<string, unknown> {{AND}  return { at: entry.ts, source: entry.source, changes: entry.changes, turnId: entry.turnId, ...(entry.reason
doctor silent on an unreadable state|packages/mindstone-core/src/doctor/doctor.ts|  if (stateProblem) {|  if (stateProblem && false) {
the when-to-use line without "just mentioned"|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|, not when just mentioned||
Q: no trusted marker, so the user is taken from metadata.sessionKey|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}  return weightingCallerKey(isConsoleOwnerTurn(metadata) && user instanceof ConsoleOwnerUser ? user.userId : undefined);|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}  return isConsoleOwnerTurn(metadata) && user instanceof ConsoleOwnerUser ? weightingCallerKey(user.userId) : memoryOwnerKeyOfSession(typeof metadata?.sessionKey === "string" ? metadata.sessionKey : undefined) ?? INSTALL_OWNER_KEY;
L2: a read takes its owner from the turn's session key|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}callerKey: weightingCallerKeyOfTurn(input.metadata), documentId|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}callerKey: memoryOwnerKeyOfSession(input.sessionKey) ?? INSTALL_OWNER_KEY, documentId
L: a read is always the install owner's|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}callerKey: weightingCallerKeyOfTurn(input.metadata), documentId|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}callerKey: INSTALL_OWNER_KEY, documentId
I: the use check takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}    const ownerKey = turn.callerKey;|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}    const ownerKey = memoryOwnerKeyOfSession(turn.sessionKey) ?? turn.callerKey;
K: the use check is always the install owner's|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}          callerKey: weightingCallerKeyOfTurn(input.metadata),\n          injected:|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}          callerKey: INSTALL_OWNER_KEY,\n          injected:
M: undo accepts any undone copy|packages/mindstone-core/src/memory/learning.ts|existsSync(undone) ? accepted(undone) : true;|existsSync(undone) ? true : true;
E: added front-matter lines get no CR|packages/mindstone-core/src/memory/experiential-weights.ts|, cr: eol === |, cr: false && eol === 
a hard-linked file is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|      try { if (lstatSync(path).nlink > 1) return undefined; } catch { return undefined; }|      void 0;
last recall recorded on the manual search|packages/mindstone-core/src/memory/search-tool.ts|import { logRecallUsage } from "./recall-usage.js";{AND}  logRecallUsage("manual",|import { logRecallUsage } from "./recall-usage.js";\nimport { recordLastRecalled as mutantRecord } from "./experiential-weights.js";{AND}  try { mutantRecord(matched.slice(0, shown).map((entry, i) => ({ memoryId: entry.hit.sourceId {PIPE}{PIPE} entry.hit.id, kind: entry.hit.kind, rank: i + 1, similarity: 0.5, score: 0.5 })), { callerKey: "" }); } catch { /* mutant */ }\n  logRecallUsage("manual",
the last recall shown past the owner rule (on the 404)|packages/mindstone-gateway/src/agent-data-routes.ts|    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };|    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found", lastRecalled: readLastRecalled([id.replace(/#\d+$/, "")], { paths: store.paths }).get(id.replace(/#\d+$/, "")) } };
a last-recall write that throws into the turn|packages/mindstone-gateway/src/index.ts|  setImmediate(() => {\n    try {\n      recordLastRecalled(recalled, { callerKey: turn.callerKey, config: turn.config, paths: turn.paths });|  recordLastRecalled(recalled, { callerKey: turn.callerKey, config: turn.config, paths: turn.paths });\n  setImmediate(() => {\n    try {
53: an unreadable sidecar overwritten by the last-recall write|packages/mindstone-core/src/memory/experiential-weights.ts|  const state = readSidecar(paths, true);\n  for (const [memoryId, hit] of best) {|  const state = readSidecar(paths, false);\n  for (const [memoryId, hit] of best) {
M1: the last recall's similarity is the final score|packages/mindstone-gateway/src/index.ts|similarity: hit.metadata?.providerScore, score: hit.score }));|similarity: hit.score, score: hit.score }));
M2: the last recall's rank always 1|packages/mindstone-gateway/src/index.ts|rank: hit.metadata?.scriRank, similarity|rank: 1, similarity
M4: a memory recalled as two chunks recorded by its last chunk, not its best rank|packages/mindstone-core/src/memory/experiential-weights.ts|    if (before && before.rank <= hit.rank) continue;\n|    void before;\n
M5: the last recall's similarity and score swapped|packages/mindstone-gateway/src/index.ts|similarity: hit.metadata?.providerScore, score: hit.score }));|similarity: hit.score, score: hit.metadata?.providerScore }));
A-N1: the last recall recorded past the owner rule|packages/mindstone-core/src/memory/experiential-weights.ts|    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, options.callerKey) {PIPE}{PIPE} UNSAFE_IDS.has(memory.memoryId)) continue;|    if (!memory {PIPE}{PIPE} UNSAFE_IDS.has(memory.memoryId)) continue;
A-N3: a last recall read under Object's own names|packages/mindstone-core/src/memory/experiential-weights.ts|    if (typeof id !== "string" {PIPE}{PIPE} UNSAFE_IDS.has(id) {PIPE}{PIPE} !Object.hasOwn(state.memories, id)) continue;|    if (typeof id !== "string") continue;
A-N5: a last recall of the wrong types read as recorded|packages/mindstone-core/src/memory/experiential-weights.ts|    const last = validLastRecalled(state.memories[id]?.lastRecalled);|    const last = state.memories[id]?.lastRecalled;\n    void validLastRecalled;
OF1: the owner's helped writes no count|packages/mindstone-core/src/memory/experiential-weights.ts|{ hitsDelta: 1, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ hitsDelta: 0, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason
OF2: the owner's prevented writes no count|packages/mindstone-core/src/memory/experiential-weights.ts|{ preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ preventedDelta: 0, lastApplied: now.toISOString() };\n  const reason
OF3: the owner's prevented counted as a use|packages/mindstone-core/src/memory/experiential-weights.ts|{ preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ hitsDelta: 1, lastApplied: now.toISOString() };\n  const reason
OF4: the owner's mark logged as the agent's|packages/mindstone-core/src/memory/experiential-weights.ts|{ paths, state, source: "owner", now, reason,|{ paths, state, source: "agent", now, reason,
OF5: the owner's cap removed|packages/mindstone-core/src/memory/experiential-weights.ts|  if (entry.caps?.[ownerCap]) return|  if (false) return
OF6: the owner's helped shares the use cap|packages/mindstone-core/src/memory/experiential-weights.ts|  return `owner-helped{PIPE}${useCapKey(conversationKey, now)}`;|  return useCapKey(conversationKey, now);
OF7: the owner's reason dropped|packages/mindstone-core/src/memory/experiential-weights.ts|  const reason: OwnerFeedbackReason = input.outcome === "helped" ? "owner_helped" : "owner_prevented";|  const reason = undefined;
OF8: the owner rule removed from the mark and the list|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }|    void 0;{AND}    if (!memory) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }
OF10: the mark and the list take the admin view rule|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }|    if (!adminMayManageMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !adminMayManageMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }
OF12: a mark on a memory that didn't come up in the conversation|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!cameUp.some((item) => item.memoryId === memory.memoryId)) return refused(404|    if (false) return refused(404
OF13: memory_feedback writes the owner source|packages/mindstone-gateway/src/experiential-weighting.ts|  recordAgentFeedback,\n{AND}        result = recordAgentFeedback({ memory, outcome, conversationKey, ...(turnId ? { turnId } : {}),|  recordAgentFeedback,\n  recordOwnerFeedback,\n{AND}        result = recordOwnerFeedback({ memory, outcome, conversationKey,
OF14: the agent's feedback logged as the owner's|packages/mindstone-core/src/memory/experiential-weights.ts|{ paths, state, source: "agent", now,|{ paths, state, source: "owner", now,
OF15: an outcome taken in any case|packages/mindstone-gateway/src/agent-data-routes.ts|  const outcome = body.outcome;|  const outcome = typeof body.outcome === "string" ? body.outcome.toLowerCase() : body.outcome;
OF16: memory_tool_found in the recall index|packages/mindstone-core/src/memory/sqlite-memory.ts|  "memory_tool_found",\n|  "memory_tool_found_x",\n
OF17: a memory found by the agent's search listed as read|packages/mindstone-gateway/src/agent-data-routes.ts|note(id, metadata.tool === "search" ? "searched" : "read", at)|note(id, metadata.tool === "search" ? "read" : "read", at)
OF18: a listed memory said not markable|packages/mindstone-gateway/src/agent-data-routes.ts|    item.canMark = true;|    item.canMark = !seen.how.has("injected");
OF19: the person's route follows the agent's switch|packages/mindstone-gateway/src/agent-data-routes.ts|    const callerKey = markCallerKey(store, input.userId);\n    const classification|    if (loaded.config?.memory?.experientialWeighting?.agentFeedback === false) return refused(404, { error: NO_MARKABLE_MEMORY }, { reason: "off", target: "memory_feedback" });\n    const callerKey = markCallerKey(store, input.userId);\n    const classification
OF20: the search's finds not recorded|packages/mindstone-gateway/src/memory-tools.ts|    if (!onFound {PIPE}{PIPE} ids.length === 0) return;|    if (!onFound {PIPE}{PIPE} ids.length === 0 {PIPE}{PIPE} tool === "search") return;
OF21: another person's memory listed in a conversation's memories|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;|    void 0;
OF25: the install's chat-derived memory listed for an admin|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;
OF26: an unmarkable memory listed with canMark false|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    item.canMark = true;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;{AND}    item.canMark = mayWeighMemory(memory, input.callerKey);
OF22: the owner's helped also takes the use cap|packages/mindstone-core/src/memory/experiential-weights.ts|  (entry.caps ??= {})[ownerCap] = true;|  (entry.caps ??= {})[ownerCap] = true;\n  if (input.outcome === "helped") (entry.caps ??= {})[useCapKey(input.conversationKey, now)] = true;
OF23: the owner's prevented also takes the agent's prevented cap|packages/mindstone-core/src/memory/experiential-weights.ts|  (entry.caps ??= {})[ownerCap] = true;|  (entry.caps ??= {})[ownerCap] = true;\n  if (input.outcome === "prevented") (entry.caps ??= {})[preventedCapKey(input.conversationKey, now)] = true;
OF24: a kb local document weighable|packages/mindstone-core/src/memory/experiential-weights.ts|    if (local.has(id) && local.get(id)!.kind !== "kb") return|    if (local.has(id)) return
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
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
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src = sys.argv[1]
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
# Type-only text (an annotation, an import tsc drops) can't be found in the build: only the last part is checked.
text = norm(open(built).read())
find, replace = unescape(sys.argv[2].split("{AND}")[-1]), unescape(sys.argv[3].split("{AND}")[-1])
strip_types = lambda value: re.sub(r"\(h: MemoryHit\[\]\)", "(h)", value)
if norm(strip_types(replace)) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(strip_types(replace)).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UG][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish experiential-weighting "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Experiential weighting mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Experiential weighting mutation check passed: all ${killed} mutants killed."
