#!/usr/bin/env bash
# Experiential weighting (#188, #199 part 1): what writes the fields SCRI ranking reads (hits, prevented,
# last_applied, critical, evergreen, half_life_days), and that auto-recall ranks with them.
#   Units (no gateway; EW_UNITS_ONLY=1 runs only these, as the mutation check does):
#   U1. Front matter: only the six keys' top-level lines change, the body is byte-identical (LF, CRLF, no front
#       matter at all), a top-level line wins over one nested under metadata:, a block value is refused.
#   U2. Ownership: the owner key of a session key, a Console user's key (long ids hashed as the gateway does).
#   U3. Resolution, per store: a memory file (front matter, shared), a learned memory (front matter, its person's),
#       a transcript chunk in the index (sidecar, its person's), a local document (sidecar, shared); LOG.md, MEMORY.md,
#       a non-owner's transcript, a KB document and an unknown id are not weighable.
#   U4. The agent's feedback and a read: helped and a read are a use (hits +1, last_applied now) under one cap per
#       memory per conversation per day; prevented is +1 under its own cap; the body never changes.
#   U5. The sidecar: a transcript chunk's fields, read back by the ranker's overlay; last_applied beats its timestamp.
#   U6. Ranking (auto-recall, recallMindStoneMemory): prevented=3 beats hits=2400 and prevented=1 does not (the
#       reference battery); a use moves a memory up; critical, evergreen and half_life_days each move it; manual search
#       (runMemorySearch) and weights:false stay raw; a KB hit is untouched.
#   U7. The use check's Definition and reading: only a certain yes to BOTH used and depended is a use; one request per
#       memory with only its state; invalid, error and refused change nothing.
#   U8. Settings: the use check is off by default and turning it on needs the advanced permission; the default-on
#       writers are free to switch.
#   U9. memory_feedback: offered only on the owner's own trusted Console turn (not a bare service-token caller's, a
#       connector's, a non-owner's, a delegated child's, an edit's, or with it switched off); an unknown memory and
#       another person's chat-derived memory are refused with the same words; a read of another person's memory is not
#       counted; the tools statement carries the when-to-use line.
#   U10. The weight log: every field change, source, ids, deltas or values, time; no text from any memory or message.
#   U11. The probe set is well formed; probe-decision.mjs --definition experiential-weighting --set passes a gold stub
#        and fails a stub that answers one false use.
#   U12. The person's own helped and prevented (recordOwnerFeedback): hits or prevented +1 and last_applied, logged
#        source owner with reason owner_helped or owner_prevented; the owner's own caps, apart from the read, agent and
#        use-check caps in both directions (they first, or the person first); a sidecar memory and a chunk id; an unreadable state refuses; memory_tool_found is not indexed.
#   U13. The recall test with recency held equal: two memories equal in every field, last_applied pinned, the mark
#        written at that same instant; the count alone moves the target ahead (helped, then prevented).
#   U14. No agent tool reaches the owner source: a source scan of packages/*/src, with its own seeded rows.
#   Gateway (token auth, pi-session, a stub with chat and decision models, recall over memory files):
#   G1. Default on: an admin's Console turn is offered memory_feedback with its when-to-use line; a non-admin's is not.
#   G2. memory_feedback helped and prevented write the front matter (body untouched), log source agent, event with
#       ids only; a second call in the same conversation is capped.
#   G3. A mindstone_memory_read is a use; a read loop in one turn counts once.
#   G4. The bump shows in GET /admin/memory/weights and in the next turn's recall event (ranking fields), and moves
#       the memory's rank.
#   G5. Ownership: admin B can't bump, read or set admin A's learned memory (same 404 as an unknown id); A can, and
#       sees it in their learned listing with its weights and weight changes; B's listing doesn't show it.
#   G6. "thanks, that helped" with no tool call writes nothing; nothing ever asks the decision model while the use
#       check is off.
#   G7. The use check on: one request per injected memory with only its state; only both-yes counts; event and log
#       hold no text; usage ledger rows under experiential_weighting.
#   G8. The admin API: the use check on needs the advanced permission; agentFeedback false removes the tool; doctor.
#   G10. The person's helped through POST /admin/memory/feedback: GET /admin/conversations/<id>/memories lists the
#        memory (injected, canMark); the click applies, logged as the owner's with its reason and audited without text;
#        the next turn's recall event shows the target ahead, its recency at or below the plain one's.
#   G11. The person's prevented, the same.
#   G12. The owner's caps: a second click is 200 capped; prevented has its own; a memory found by the agent's search,
#        or read by it, is listed as such and markable; a read or the agent's helped earlier doesn't swallow the click.
#   G13. Scope: a memory that didn't come up in the conversation, a made-up conversation, another admin's memory and
#        the install's learned memory are the unknown 404, and the last isn't listed; every listed memory is markable;
#        no user id 400, a non-admin 403.
#   G16. Across every list the checks above fetch, no listed memory has canMark false.
#   G14. Bodies: each wrong shape is 400 with nothing written; a chunk id reads as its memory; an unreadable weights
#        state is 409, an unreadable transcript 503 on both routes.
#   G15. Only a click writes an owner count; the agent's call writes source agent; with agentFeedback and agentSaves
#        off, the person's click still applies.
# Binds gateway port base+82; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-weighting-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 82))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-} ${gold_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export EW_TOKEN="weighting-smoke-service-token" EW_ADMIN_TOKEN="weighting-smoke-admin-token"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
cd "${PROJECT_ROOT}"
echo "== Experiential weighting smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

# --- Units.
units_failed=""
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
const unitRoot = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-units-"));
process.env.MINDSTONE_AGENT_RUNTIME_DIR = unitRoot;
process.env.PI_CODING_AGENT_DIR = path.join(unitRoot, "pi-agent");
const core = await import("./packages/mindstone-core/dist/index.js");
const {
  runtimePathsFromEnv, rewriteFrontmatterFields, parseMarkdown, memoryOwnerKeyOfSession, consoleUserOwnerKey, resolveWeightableMemories,
  recordAgentFeedback, recordAutomaticUse, readExperientialFields, overlayExperientialFields, setMemoryWeightSettings, mayWeighMemory,
  recallMindStoneMemory, createLocalMemoryRecallProvider, discoverFileMemoryDocuments, runMemorySearch, indexSqliteMemorySources,
  EXPERIENTIAL_WEIGHTING_DEFINITION, readWeightingAnswers, weighInjectedMemories, experientialWeightingOn, experientialWeightingSettings,
  experientialLogPath, experientialStatePath, rankMemoryHitsWithScri, recentWeightChanges,
  weightingConversationKey, adminMayManageMemory, learnedMemoryOwnerKey, experientialStateProblem,
  recordLastRecalled, readLastRecalled,
} = core;
const { consoleConversationSessionKey } = await import("./packages/mindstone-gateway/dist/index.js");
const { memoryFeedbackToolForTurn, countMemoryRead } = await import("./packages/mindstone-gateway/dist/experiential-weighting.js");
const { toolsStatement } = await import("./packages/mindstone-gateway/dist/pi-tools-statement-extension.js");
const { isAdvancedChange } = await import("./packages/mindstone-gateway/dist/admin-api.js");
const bad = [];
const paths = runtimePathsFromEnv();
fs.mkdirSync(paths.memoryDir, { recursive: true });
const write = (rel, text) => { const p = path.join(paths.dataDir, rel); fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, text); return p; };
const bodyOf = (raw) => raw.slice(raw.indexOf("\n---", 4));
const logLines = () => fs.existsSync(experientialLogPath(paths)) ? fs.readFileSync(experientialLogPath(paths), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];

// U1. Front matter.
{
  const lf = "---\nname: Alpha\nhits: 4\nmetadata:\n  critical: true\n---\n\nAlpha body line one.\n---\nnot front matter\n";
  const out = rewriteFrontmatterFields(lf, { hits: 5, last_applied: "2026-12-01T00:00:00.000Z", critical: false });
  if (bodyOf(out) !== bodyOf(lf)) bad.push("U1 the body changed (LF)");
  const fm = parseMarkdown(out).frontmatter;
  if (fm.hits !== "5" || fm.last_applied !== "2026-12-01T00:00:00.000Z" || fm.critical !== "false" || fm.name !== "Alpha") bad.push("U1 the fields: " + JSON.stringify(fm));
  const crlf = "---\r\nname: Beta\r\n---\r\nBeta body.\r\n";
  const out2 = rewriteFrontmatterFields(crlf, { prevented: 1 });
  if (!out2.endsWith("\r\n---\r\nBeta body.\r\n") || !out2.includes("prevented: 1\r\n") || parseMarkdown(out2).frontmatter.prevented !== "1") bad.push("U1 CRLF: " + JSON.stringify(out2));
  const none = "Gamma has no front matter.\n";
  const out3 = rewriteFrontmatterFields(none, { hits: 1 });
  if (!out3.endsWith("\n\n" + none) || parseMarkdown(out3).frontmatter.hits !== "1" || parseMarkdown(out3).body !== none.trim()) bad.push("U1 no front matter: " + JSON.stringify(out3));
  let refused = false;
  try { rewriteFrontmatterFields("---\nhits: >-\n  3\n---\nbody\n", { hits: 4 }); } catch { refused = true; }
  if (!refused) bad.push("U1 a block value should be refused");
  if (rewriteFrontmatterFields(lf, { half_life_days: null }) !== lf) bad.push("U1 clearing an absent key changed the file");
  // S1 regression: LF front matter, CRLF body. The four keys stay in the front matter with their values; the body is
  // byte-identical; nothing is prepended.
  const sk = "agent:console:console:admin-a:c1";
  const mixed = `---\nlearned: true\nsession_key: ${sk}\ncritical: true\ninvariant: Never book a Friday meeting.\n---\n\nLine one\r\nLine two\r\n`;
  const outMixed = rewriteFrontmatterFields(mixed, { hits: 3, last_applied: "2026-12-06T00:00:00.000Z" });
  const fmMixed = parseMarkdown(outMixed).frontmatter;
  if (fmMixed.learned !== "true" || fmMixed.session_key !== sk || fmMixed.critical !== "true" || fmMixed.invariant !== "Never book a Friday meeting." || fmMixed.hits !== "3") bad.push("U1 LF front matter, CRLF body: the keys: " + JSON.stringify(fmMixed));
  if (outMixed.slice(outMixed.indexOf("\n---", 4)) !== mixed.slice(mixed.indexOf("\n---", 4)) || !outMixed.startsWith("---\nlearned: true\n") || (outMixed.match(/^---$/gm) ?? []).length !== 2) bad.push("U1 LF front matter, CRLF body: the body or a second block: " + JSON.stringify(outMixed));
  // CRLF front matter, LF body.
  const crlfHead = "---\r\nname: Crlf\r\ncritical: true\r\n---\r\nBody line\nSecond line\n";
  const outCrlf = rewriteFrontmatterFields(crlfHead, { hits: 1 });
  if (!outCrlf.startsWith("---\r\nname: Crlf\r\ncritical: true\r\nhits: 1\r\n---\r\n") || !outCrlf.endsWith("Body line\nSecond line\n") || parseMarkdown(outCrlf).frontmatter.critical !== "true") bad.push("U1 CRLF front matter, LF body: " + JSON.stringify(outCrlf));
  // CRLF front matter gaining two lines: both added lines end in CRLF.
  const outCrlf2 = rewriteFrontmatterFields("---\r\nname: Two\r\n---\r\nBody\r\n", { hits: 1, last_applied: "2026-12-06T00:00:00.000Z" });
  if (outCrlf2 !== "---\r\nname: Two\r\nhits: 1\r\nlast_applied: 2026-12-06T00:00:00.000Z\r\n---\r\nBody\r\n") bad.push("U1 CRLF front matter gaining two lines: " + JSON.stringify(outCrlf2));
  // A byte-order mark stays first, and the front matter after it is the one rewritten.
  const bomFile = "\uFEFF---\nname: Bom\ncritical: true\n---\nBom body.\n";
  const outBom = rewriteFrontmatterFields(bomFile, { hits: 2 });
  if (outBom !== "\uFEFF---\nname: Bom\ncritical: true\nhits: 2\n---\nBom body.\n" || parseMarkdown(outBom).frontmatter.critical !== "true" || parseMarkdown(outBom).body !== "Bom body.") bad.push("U1 a BOM: " + JSON.stringify(outBom));
  // An opened front matter never closed is refused, never prepended to.
  for (const [label, raw] of [["unclosed", "---\nname: Open\ncritical: true\nBody with no closing line.\n"], ["block |+", "---\nhits: |+\n  5\n---\nb\n"], ["block >+", "---\nhits: >+\n  5\n---\nb\n"], ["block |2", "---\nprevented: |2\n  5\n---\nb\n"], ["block >-2 # note", "---\nhits: >-2 # note\n  5\n---\nb\n"]]) {
    let refused = false;
    try { rewriteFrontmatterFields(raw, { hits: 4, prevented: 1 }); } catch { refused = true; }
    if (!refused) bad.push(`U1 ${label} should be refused`);
  }
}

// U2. Ownership.
if (memoryOwnerKeyOfSession(consoleConversationSessionKey("admin-a", "c1")) !== consoleUserOwnerKey("admin-a")) bad.push("U2 admin A's key");
const longId = "u".repeat(90);
if (memoryOwnerKeyOfSession(consoleConversationSessionKey(longId, "c1")) !== consoleUserOwnerKey(longId)) bad.push("U2 a long id's key");
if (memoryOwnerKeyOfSession(consoleConversationSessionKey("admin-b", "c1")) === consoleUserOwnerKey("admin-a")) bad.push("U2 admin B is not admin A");
if (memoryOwnerKeyOfSession("agent:default:main") !== "install-owner" || memoryOwnerKeyOfSession(undefined) !== undefined) bad.push("U2 the install owner and unknown");
if (memoryOwnerKeyOfSession(consoleConversationSessionKey("non-owner:user-c", "c1")) === consoleUserOwnerKey("user-c")) bad.push("U2 a non-owner is not an admin");
if (memoryOwnerKeyOfSession(`${consoleConversationSessionKey("admin-a", "c1")}:mindstone-delegate:x1`) !== consoleUserOwnerKey("admin-a")) bad.push("U2 a delegated child is its parent's");
if (weightingConversationKey("agent:console:console:a:c1:mindstone-delegate:x1-research") !== "agent:console:console:a:c1" || weightingConversationKey("agent:default:main") !== "agent:default:main") bad.push("U2 a delegated child's conversation is its parent's");
if (learnedMemoryOwnerKey(undefined) !== "install-owner" || learnedMemoryOwnerKey("agent:default:main") !== "install-owner") bad.push("U2 a learned memory with no Console session is the install's");
{
  const chatA = { memoryId: "learned:x", class: "chat", ownerKey: consoleUserOwnerKey("admin-a"), store: "frontmatter" };
  const install = { memoryId: "learned:y", class: "chat", ownerKey: "install-owner", store: "frontmatter" };
  if (!adminMayManageMemory(chatA, consoleUserOwnerKey("admin-a")) || adminMayManageMemory(chatA, consoleUserOwnerKey("admin-b")) || !adminMayManageMemory(install, consoleUserOwnerKey("admin-b"))) bad.push("U2 the admin view rule");
  if (mayWeighMemory(install, consoleUserOwnerKey("admin-b")) || !mayWeighMemory(install, "install-owner")) bad.push("U2 a writer may change an install memory only on the install owner's own turn");
}

// U3. Resolution, per store.
const adminAKey = consoleConversationSessionKey("admin-a", "conv-a");
const shared = write("memory/ew-shared.md", "---\nname: Shared note\n---\n\nShared harbor note EW-SHARED.\n");
const learned = write("memory/learned/2026/12/20261201T000000000Z-aaaaaaaa.md", `---\nlearned: true\nname: Learned\nkind: fact\nsession_key: ${adminAKey}\n---\n\nAdmin A learned harbor fact EW-LEARNED.\n`);
write("LOG.md", "# Log\n\nA log line about the harbor.\n");
write("memory/MEMORY.md", "# Memory\n\nAn index line about the harbor.\n");
const tFile = "ew-transcript.jsonl";
fs.mkdirSync(paths.transcriptDir, { recursive: true });
const tEntries = [
  { id: "t-u1", role: "user", text: "Where is the harbor key kept?", sessionKey: adminAKey, timestamp: "2026-01-01T00:00:00.000Z", source: { substrate: "openai" }, metadata: { ownerTurn: true } },
  { id: "t-a1", role: "assistant", text: "The harbor key is in the blue box.", sessionKey: adminAKey, timestamp: "2026-01-01T00:00:01.000Z", source: { substrate: "openai" } },
  { id: "t-u2", role: "user", text: "Non-owner harbor question here.", sessionKey: consoleConversationSessionKey("non-owner:user-c", "c9"), timestamp: "2026-01-01T00:00:02.000Z", source: { substrate: "openai" }, metadata: { ownerTurn: false } },
];
fs.writeFileSync(path.join(paths.transcriptDir, tFile), tEntries.map((e) => JSON.stringify(e)).join("\n") + "\n");
indexSqliteMemorySources({ config: { memory: { vectorStore: "sqlite-vec", transcripts: { includeNonOwner: true } } }, paths, transcriptFile: tFile });
const config = { memory: { localDocuments: [{ id: "local-note", kind: "custom", title: "Local", text: "Local harbor document." }, { id: "local-kb", kind: "kb", title: "KB", text: "A KB harbor document." }] } };
const ids = ["memory:memory/ew-shared.md", "learned:memory/learned/2026/12/20261201T000000000Z-aaaaaaaa.md", `transcript:${tFile}:t-a1`, `transcript:${tFile}:t-u2`, "local-note", "local-kb", "log:LOG.md", "memory:memory/MEMORY.md", "memory:memory/nope.md", "memory:memory/ew-shared.md#0"];
const resolved = resolveWeightableMemories(ids, { config, paths });
const r = (id) => resolved.get(id);
if (r(ids[0])?.class !== "shared" || r(ids[0])?.store !== "frontmatter") bad.push("U3 a memory file: " + JSON.stringify(r(ids[0])));
if (r(ids[1])?.class !== "chat" || r(ids[1])?.ownerKey !== consoleUserOwnerKey("admin-a") || r(ids[1])?.store !== "frontmatter") bad.push("U3 a learned memory: " + JSON.stringify(r(ids[1])));
if (r(ids[2])?.class !== "chat" || r(ids[2])?.ownerKey !== consoleUserOwnerKey("admin-a") || r(ids[2])?.store !== "sidecar") bad.push("U3 a transcript chunk: " + JSON.stringify(r(ids[2])));
if (r(ids[4])?.class !== "shared" || r(ids[4])?.store !== "sidecar") bad.push("U3 a local document: " + JSON.stringify(r(ids[4])));
for (const i of [3, 5, 6, 7, 8]) if (r(ids[i])) bad.push(`U3 ${ids[i]} should not be weighable: ` + JSON.stringify(r(ids[i])));
if (r(ids[9])?.memoryId !== ids[0]) bad.push("U3 a chunk id resolves to its memory");
if (!mayWeighMemory(r(ids[1]), consoleUserOwnerKey("admin-a")) || mayWeighMemory(r(ids[1]), consoleUserOwnerKey("admin-b")) || mayWeighMemory(r(ids[1]), undefined)) bad.push("U3 the owner rule on a learned memory");
if (!mayWeighMemory(r(ids[0]), consoleUserOwnerKey("admin-b"))) bad.push("U3 a shared memory is any admin's to weight");
{
  // A symlinked memory file, and a file in a symlinked folder that points outside the store, are not weighable.
  const outside = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-outside-"));
  fs.writeFileSync(path.join(outside, "target.md"), "Linked note kept outside.\n");
  fs.mkdirSync(path.join(outside, "dir"));
  fs.writeFileSync(path.join(outside, "dir", "inner.md"), "Inner note kept outside.\n");
  fs.symlinkSync(path.join(outside, "target.md"), path.join(paths.memoryDir, "ew-link.md"));
  fs.symlinkSync(path.join(outside, "dir"), path.join(paths.memoryDir, "ew-linkdir"));
  // A link to a file inside the store: its real path is in the store, so only the link check stops it.
  fs.symlinkSync(shared, path.join(paths.memoryDir, "ew-link-in.md"));
  const linkIds = ["memory:memory/ew-link.md", "memory:memory/ew-linkdir/inner.md", "memory:memory/ew-link-in.md"];
  const discovered = new Set(discoverFileMemoryDocuments({ paths }).map((d) => d.id));
  if (!linkIds.every((id) => discovered.has(id))) bad.push("U3 discovery should find the linked files (the precondition): " + [...discovered].filter((d) => d.includes("link")));
  // A hard link to a store file: both names are refused (a rename would split them).
  fs.writeFileSync(path.join(paths.memoryDir, "ew-hard-a.md"), "Hard linked note.\n");
  fs.linkSync(path.join(paths.memoryDir, "ew-hard-a.md"), path.join(paths.memoryDir, "ew-hard-b.md"));
  const hard = resolveWeightableMemories(["memory:memory/ew-hard-a.md", "memory:memory/ew-hard-b.md"], { paths });
  if (hard.size !== 0) bad.push("U3 a hard-linked file should not be weighable: " + JSON.stringify([...hard.keys()]));
  fs.unlinkSync(path.join(paths.memoryDir, "ew-hard-b.md"));
  if (!resolveWeightableMemories(["memory:memory/ew-hard-a.md"], { paths }).size) bad.push("U3 the file left alone after its second link goes should be weighable again");
  fs.unlinkSync(path.join(paths.memoryDir, "ew-hard-a.md"));
  const linked = resolveWeightableMemories(linkIds, { paths });
  if (linked.size !== 0) bad.push("U3 a symlinked file or folder should not be weighable: " + JSON.stringify([...linked.keys()]));
  // Even handed a resolved memory by mistake, the writer never writes through a link.
  let threw = false;
  try { recordAgentFeedback({ memory: { memoryId: linkIds[0], class: "shared", store: "frontmatter", path: path.join(paths.memoryDir, "ew-link.md") }, outcome: "helped", conversationKey: "conv-link", paths }); } catch { threw = true; }
  if (!threw || !fs.lstatSync(path.join(paths.memoryDir, "ew-link.md")).isSymbolicLink() || fs.readFileSync(path.join(outside, "target.md"), "utf8") !== "Linked note kept outside.\n") bad.push("U3 a write through a link");
  fs.unlinkSync(path.join(paths.memoryDir, "ew-link.md"));
  fs.unlinkSync(path.join(paths.memoryDir, "ew-link-in.md"));
  fs.unlinkSync(path.join(paths.memoryDir, "ew-linkdir"));
  fs.rmSync(outside, { recursive: true, force: true });
}

// U4. Agent feedback and a read: one use cap, prevented's own cap, the body untouched.
{
  const memory = r(ids[0]);
  const before = fs.readFileSync(shared, "utf8");
  const t0 = new Date("2026-12-06T10:00:00.000Z");
  const a = recordAgentFeedback({ memory, outcome: "helped", conversationKey: "conv-1", turnId: "turn-1", paths, now: t0 });
  const after = fs.readFileSync(shared, "utf8");
  if (!a.applied || bodyOf(after) !== bodyOf(before) || parseMarkdown(after).frontmatter.hits !== "1" || parseMarkdown(after).frontmatter.last_applied !== t0.toISOString()) bad.push("U4 helped: " + JSON.stringify(a) + " " + JSON.stringify(parseMarkdown(after).frontmatter));
  const b = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: "conv-1", paths, now: new Date("2026-12-06T11:00:00.000Z") });
  const c = recordAgentFeedback({ memory, outcome: "helped", conversationKey: "conv-1", paths, now: new Date("2026-12-06T12:00:00.000Z") });
  if (b.applied || !b.capped || c.applied || readExperientialFields(memory, { paths }).hits !== 1) bad.push("U4 the shared use cap: " + JSON.stringify({ b, c }));
  const d = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: "conv-2", paths, now: new Date("2026-12-06T13:00:00.000Z") });
  const e = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: "conv-1", paths, now: new Date("2026-12-07T09:00:00.000Z") });
  if (!d.applied || !e.applied || readExperientialFields(memory, { paths }).hits !== 3) bad.push("U4 another conversation or another day: " + JSON.stringify(readExperientialFields(memory, { paths })));
  const p1 = recordAgentFeedback({ memory, outcome: "prevented", conversationKey: "conv-1", paths, now: new Date("2026-12-07T10:00:00.000Z") });
  const p2 = recordAgentFeedback({ memory, outcome: "prevented", conversationKey: "conv-1", paths, now: new Date("2026-12-07T10:30:00.000Z") });
  const f = readExperientialFields(memory, { paths });
  if (!p1.applied || p2.applied || f.prevented !== 1 || f.hits !== 3 || f.last_applied !== "2026-12-07T10:00:00.000Z") bad.push("U4 prevented and its cap: " + JSON.stringify(f));
  if (bodyOf(fs.readFileSync(shared, "utf8")) !== bodyOf(before)) bad.push("U4 the body changed");
  // Cap keys older than 3 days are dropped when the sidecar is written, and a memory left with nothing is dropped whole.
  const state0 = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8"));
  state0.memories["memory:memory/gone.md"] = { caps: { "aaaaaaaaaaaaaaaa|2026-11-01": true } };
  state0.memories[ids[0]].caps["bbbbbbbbbbbbbbbb|2026-11-02"] = true;
  fs.writeFileSync(experientialStatePath(paths), JSON.stringify(state0));
  recordAutomaticUse({ memory, reason: "memory_read", conversationKey: "conv-prune", paths, now: new Date("2026-12-08T09:00:00.000Z") });
  const state1 = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8"));
  if (state1.memories["memory:memory/gone.md"] || state1.memories[ids[0]].caps["bbbbbbbbbbbbbbbb|2026-11-02"] || Object.keys(state1.memories[ids[0]].caps).some((k) => k.endsWith("2026-12-04"))) bad.push("U4 pruning: " + JSON.stringify(state1.memories));
  if (!Object.keys(state1.memories[ids[0]].caps).some((k) => k.endsWith("2026-12-07")) || !Object.keys(state1.memories[ids[0]].caps).some((k) => k.endsWith("2026-12-08"))) bad.push("U4 pruning kept too little: " + JSON.stringify(state1.memories[ids[0]]));
  // An unreadable sidecar pauses every write and says why.
  const good = fs.readFileSync(experientialStatePath(paths), "utf8");
  fs.writeFileSync(experientialStatePath(paths), "{ not json");
  let paused = false;
  try { recordAutomaticUse({ memory, reason: "memory_read", conversationKey: "conv-broken", paths }); } catch { paused = true; }
  if (!paused || !experientialStateProblem(paths)) bad.push("U4 an unreadable sidecar should pause writes and be reported");
  fs.writeFileSync(experientialStatePath(paths), good);
  if (experientialStateProblem(paths)) bad.push("U4 a readable sidecar reported as a problem");
}

// U5b. The last recall: numbers only, the latest replaces the one before, KB hits skipped, old ones pruned; only a
// memory the caller may weight; a memory recalled as two chunks once, with its better rank; a damaged entry reads as none.
{
  write("memory/lr-a.md", "Last recall note A.\n");
  write("memory/lr-b.md", "Last recall note B.\n");
  write("memory/lr-bad.md", "Last recall note bad.\n");
  const A = "memory:memory/lr-a.md";
  const keyA = consoleUserOwnerKey("admin-a");
  const t0 = new Date("2026-12-01T10:00:00.000Z");
  const n = recordLastRecalled([
    { memoryId: A, kind: "custom", rank: 2, similarity: 0.61234, score: 0.7 },
    { memoryId: "local-kb", kind: "kb", rank: 1, similarity: 0.9, score: 0.9 },
    { memoryId: "memory:memory/lr-bad.md", kind: "custom", rank: "first", similarity: 0.5, score: 0.5 },
  ], { paths, config, callerKey: keyA, now: t0 });
  const got = readLastRecalled([A, "local-kb", "memory:memory/lr-bad.md"], { paths });
  if (n !== 1 || got.size !== 1 || JSON.stringify(got.get(A)) !== JSON.stringify({ at: t0.toISOString(), rank: 2, similarity: 0.6123, score: 0.7 })) bad.push("U5b the last recall: " + JSON.stringify([n, [...got]]));
  recordLastRecalled([{ memoryId: A, kind: "custom", rank: 1, similarity: 0.8, score: 0.9 }], { paths, callerKey: keyA, now: new Date("2026-12-02T10:00:00.000Z") });
  if (readLastRecalled([A], { paths }).get(A)?.rank !== 1) bad.push("U5b the latest recall should replace the one before");
  // Two chunks of one memory (the worse first): one record, under the memory's id, with the better rank.
  const nTwo = recordLastRecalled([
    { memoryId: `${A}#1`, kind: "custom", rank: 4, similarity: 0.3, score: 0.3 },
    { memoryId: `${A}#0`, kind: "custom", rank: 3, similarity: 0.4, score: 0.4 },
  ], { paths, callerKey: keyA, now: new Date("2026-12-02T11:00:00.000Z") });
  const two = readLastRecalled([A, `${A}#0`, `${A}#1`], { paths });
  if (nTwo !== 1 || two.size !== 1 || two.get(A)?.rank !== 3 || two.get(A)?.similarity !== 0.4) bad.push("U5b two chunks of one memory: " + JSON.stringify([nTwo, [...two]]));
  // The owner rule: admin B's recall of admin A's learned memory is not recorded; admin A's own is.
  const LEARNED_U = ids[1];
  if (recordLastRecalled([{ memoryId: LEARNED_U, kind: "learned", rank: 1, similarity: 0.5, score: 0.5 }], { paths, callerKey: consoleUserOwnerKey("admin-b"), now: t0 }) !== 0 || readLastRecalled([LEARNED_U], { paths }).size) bad.push("U5b admin B's recall should not record admin A's memory");
  if (recordLastRecalled([{ memoryId: LEARNED_U, kind: "learned", rank: 1, similarity: 0.5, score: 0.5 }], { paths, callerKey: keyA, now: t0 }) !== 1) bad.push("U5b admin A's own recall should record");
  // A similarity outside 0..1 is never recorded.
  if (recordLastRecalled([{ memoryId: "memory:memory/lr-b.md", kind: "custom", rank: 1, similarity: 1.5, score: 0.5 }], { paths, callerKey: keyA }) !== 0) bad.push("U5b a similarity above 1 should not be recorded");
  // A damaged entry reads as none, and ids naming Object's own properties are only ever keys.
  {
    const st = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8"));
    const valid = { at: "2026-12-02T10:00:00.000Z", rank: 1, similarity: 0.5, score: 0.5 };
    st.memories["memory:memory/lr-bad.md"] = { lastRecalled: { at: "yesterday", rank: "1", similarity: 2, score: null } };
    st.memories["memory:memory/lr-b.md"] = { lastRecalled: { ...valid, rank: 0 } };
    const memJson = "{" + [...Object.entries(st.memories).map(([k, v]) => `${JSON.stringify(k)}:${JSON.stringify(v)}`), `"__proto__":{"lastRecalled":${JSON.stringify(valid)}}`, `"constructor":{"lastRecalled":${JSON.stringify(valid)}}`].join(",") + "}";
    const raw = JSON.stringify({ ...st, memories: "@MEMORIES@" }).replace('"@MEMORIES@"', memJson);
    fs.writeFileSync(experientialStatePath(paths), raw);
    const damaged = readLastRecalled(["memory:memory/lr-bad.md", "memory:memory/lr-b.md", "__proto__", "constructor", "toString"], { paths });
    if (damaged.size) bad.push("U5b damaged entries and Object's own names should read as none: " + JSON.stringify([...damaged]));
    // A write keeps the odd keys as plain keys and never reaches Object.prototype.
    recordLastRecalled([{ memoryId: A, kind: "custom", rank: 2, similarity: 0.5, score: 0.5 }], { paths, callerKey: keyA, now: new Date("2026-12-02T12:00:00.000Z") });
    const after = fs.readFileSync(experientialStatePath(paths), "utf8");
    if (!after.includes('"__proto__":{') || ({}).lastRecalled !== undefined || Object.prototype.lastRecalled !== undefined) bad.push("U5b the write with a __proto__ key: " + after.slice(0, 300));
    const clean = JSON.parse(after);
    const odd = new Set(["memory:memory/lr-bad.md", "memory:memory/lr-b.md", "__proto__", "constructor"]);
    clean.memories = Object.fromEntries(Object.entries(clean.memories).filter(([k]) => !odd.has(k)));
    fs.writeFileSync(experientialStatePath(paths), JSON.stringify(clean));
    if (fs.readFileSync(experientialStatePath(paths), "utf8").includes("__proto__")) bad.push("U5b the clean-up kept the __proto__ key");
  }
  // 31 days later, on any write, an old last recall (with nothing else kept) is dropped whole.
  recordLastRecalled([{ memoryId: "memory:memory/lr-b.md", kind: "custom", rank: 1, similarity: 0.5, score: 0.5 }], { paths, callerKey: keyA, now: new Date("2027-01-03T10:00:00.000Z") });
  const pruned = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8")).memories;
  if (pruned[A] || pruned[LEARNED_U]?.lastRecalled || !pruned["memory:memory/lr-b.md"]) bad.push("U5b pruning old last recalls: " + JSON.stringify(Object.keys(pruned)));
  const st = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8")); delete st.memories["memory:memory/lr-b.md"]; fs.writeFileSync(experientialStatePath(paths), JSON.stringify(st));
  for (const f of ["lr-a.md", "lr-b.md", "lr-bad.md"]) fs.rmSync(path.join(paths.memoryDir, f));
}

// U5. The sidecar (a transcript chunk).
{
  const memory = r(ids[2]);
  const now = new Date();
  recordAgentFeedback({ memory, outcome: "helped", conversationKey: "conv-t", paths, now });
  const state = JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8"));
  if (state.memories[ids[2]]?.fields?.hits !== 1) bad.push("U5 the sidecar: " + JSON.stringify(state.memories[ids[2]]));
  const hit = { id: `${ids[2]}#0`, chunkId: `${ids[2]}#0`, sourceId: ids[2], ordinal: 0, kind: "transcript", text: "x", score: 0.5, timestamp: "2026-01-01T00:00:01.000Z", metadata: {} };
  const [over] = overlayExperientialFields([hit], { paths });
  if (over.metadata.hits !== 1 || over.metadata.last_applied !== now.toISOString()) bad.push("U5 the overlay: " + JSON.stringify(over.metadata));
  const ranked = rankMemoryHitsWithScri([over]).hits[0];
  if (!(ranked.metadata.scri.recencyBoost > 0.039)) bad.push("U5 last_applied should beat the old timestamp for recency: " + ranked.metadata.scri.recencyBoost);
  const kb = { ...hit, kind: "kb", sourceId: ids[2] };
  if (overlayExperientialFields([kb], { paths })[0].metadata.hits !== undefined) bad.push("U5 a KB hit is never overlaid");
  if (JSON.stringify(state).includes("harbor")) bad.push("U5 the sidecar holds text");
}

// U6. Ranking.
const rankDir = "memory/rank";
const stamp = "2026-12-01T00:00:00.000Z";
const recallOrder = async (query, extra = {}) => {
  const docs = discoverFileMemoryDocuments({ paths }).filter((d) => d.id.startsWith(`memory:${rankDir}/`));
  const result = await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: query }], provider: createLocalMemoryRecallProvider(docs), config: { minScore: 0.05, maxResults: 8, maxPromptTokens: 4000 }, ...extra });
  return (result?.hits ?? []).map((h) => h.sourceId.replace(`memory:${rankDir}/`, "").replace(".md", ""));
};
write(`${rankDir}/a-odometer.md`, `---\nhits: 2400\nlast_applied: ${stamp}\n---\n\nQuay gate code odometer.\n`);
write(`${rankDir}/z-authority.md`, `---\nprevented: 0\nlast_applied: ${stamp}\n---\n\nQuay gate code authority.\n`);
{
  const memories = resolveWeightableMemories([`memory:${rankDir}/z-authority.md`], { paths });
  const z = memories.get(`memory:${rankDir}/z-authority.md`);
  if ((await recallOrder("quay gate code"))[0] !== "a-odometer") bad.push("U6 hits=2400 should lead at first: " + (await recallOrder("quay gate code")));
  // prevented 1, with last_applied kept equal (only the count differs).
  setMemoryWeightSettings({ memory: z, paths });
  fs.writeFileSync(z.path, rewriteFrontmatterFields(fs.readFileSync(z.path, "utf8"), { prevented: 1 }));
  if ((await recallOrder("quay gate code"))[0] !== "a-odometer") bad.push("U6 prevented=1 should still lose to hits=2400");
  fs.writeFileSync(z.path, rewriteFrontmatterFields(fs.readFileSync(z.path, "utf8"), { prevented: 3 }));
  const order3 = await recallOrder("quay gate code");
  if (order3[0] !== "z-authority") bad.push("U6 prevented=3 should beat hits=2400: " + order3);
  // Manual search stays raw: by its own score and id, whatever the weights.
  const docs = discoverFileMemoryDocuments({ paths }).filter((d) => d.id.startsWith(`memory:${rankDir}/`));
  const manual = await runMemorySearch({ query: "quay gate code" }, { provider: () => createLocalMemoryRecallProvider(docs), documents: () => docs });
  if (!(manual.details.hitIds?.[0] ?? "").includes("a-odometer")) bad.push("U6 manual search should stay raw-ranked: " + JSON.stringify(manual.details.hitIds));
}
// A use moves a memory up; critical, evergreen and half_life_days each move it.
write(`${rankDir}/b-plain.md`, "Lantern shed hook plain.\n");
write(`${rankDir}/y-used.md`, "Lantern shed hook used.\n");
{
  if ((await recallOrder("lantern shed hook"))[0] !== "b-plain") bad.push("U6 the tie should go to b-plain at first");
  const y = resolveWeightableMemories([`memory:${rankDir}/y-used.md`], { paths }).get(`memory:${rankDir}/y-used.md`);
  recordAutomaticUse({ memory: y, reason: "memory_read", conversationKey: "conv-rank", paths });
  if ((await recallOrder("lantern shed hook"))[0] !== "y-used") bad.push("U6 a use should move y-used up: " + (await recallOrder("lantern shed hook")));
}
for (const [label, settings] of [["critical", { critical: true }], ["evergreen", { evergreen: true }]]) {
  write(`${rankDir}/c-${label}-plain.md`, `Pier ${label} rope plain.\n`);
  write(`${rankDir}/x-${label}-set.md`, `Pier ${label} rope set.\n`);
  if ((await recallOrder(`pier ${label} rope`))[0] !== `c-${label}-plain`) bad.push(`U6 ${label}: the tie first`);
  const m = resolveWeightableMemories([`memory:${rankDir}/x-${label}-set.md`], { paths }).get(`memory:${rankDir}/x-${label}-set.md`);
  setMemoryWeightSettings({ memory: m, paths, ...settings });
  if ((await recallOrder(`pier ${label} rope`))[0] !== `x-${label}-set`) bad.push(`U6 ${label} should move it up`);
}
{
  const old = new Date(Date.now() - 60 * 86_400_000).toISOString();
  write(`${rankDir}/d-half-plain.md`, `---\nlast_applied: ${old}\n---\n\nDock halflife chain plain.\n`);
  write(`${rankDir}/w-half-set.md`, `---\nlast_applied: ${old}\n---\n\nDock halflife chain set.\n`);
  if ((await recallOrder("dock halflife chain"))[0] !== "d-half-plain") bad.push("U6 half-life: the tie first");
  const m = resolveWeightableMemories([`memory:${rankDir}/w-half-set.md`], { paths }).get(`memory:${rankDir}/w-half-set.md`);
  setMemoryWeightSettings({ memory: m, paths, halfLifeDays: 365 });
  if ((await recallOrder("dock halflife chain"))[0] !== "w-half-set") bad.push("U6 a longer half-life should move it up");
}
{
  // weights:false: the hits' stored metadata as it is. A sidecar-held count (a local document) then has no effect.
  const docs = [{ id: "ew-local-a", kind: "custom", text: "Buoy chain anchor a." }, { id: "ew-local-z", kind: "custom", text: "Buoy chain anchor z." }];
  const localCfg = { memory: { localDocuments: docs } };
  const z = resolveWeightableMemories(["ew-local-z"], { config: localCfg, paths }).get("ew-local-z");
  for (let i = 0; i < 3; i += 1) recordAgentFeedback({ memory: z, outcome: "prevented", conversationKey: `conv-local-${i}`, paths });
  const run = async (extra) => ((await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: "buoy chain anchor" }], provider: createLocalMemoryRecallProvider(docs), config: { minScore: 0.05 }, ...extra }))?.hits ?? []).map((h) => h.id);
  if ((await run({}))[0] !== "ew-local-z") bad.push("U6 a local document's sidecar counts should rank it up");
  if ((await run({ weights: false }))[0] !== "ew-local-a") bad.push("U6 weights:false should stay raw");
}

// U7. The use check's Definition and reading.
{
  const d = EXPERIENTIAL_WEIGHTING_DEFINITION;
  if (d.name !== "experiential_weighting" || d.version !== 1 || d.calibrated !== false || d.questions.map((q) => q.id).join() !== "used,depended,contradicted" || d.questions.some((q) => q.group !== "memory" || q.type !== "noul" || !(q.abstainBelow > 0.5))) bad.push("U7 the Definition");
  const a = (used, depended, cu = true, cd = true) => ({ answers: { used: { type: "noul", value: used, probability: 0.9, certain: cu }, depended: { type: "noul", value: depended, probability: 0.9, certain: cd } } });
  const table = [[a(true, true), "used"], [a(true, false), "not_depended"], [a(false, true), "not_used"], [a(true, true, false, true), "uncertain"], [a(true, true, true, false), "uncertain"], [{ answers: { used: { type: "noul", value: true, probability: 0.9, certain: true } } }, "error"]];
  for (const [run, want] of table) if (readWeightingAnswers(run) !== want) bad.push(`U7 reading ${JSON.stringify(run.answers)}: ${readWeightingAnswers(run)} not ${want}`);
  const states = [];
  const out = await weighInjectedMemories({
    ownerMessage: "What is the gate code?", reply: "It is 4471.", model: "decider",
    candidates: [{ key: "k1", text: "Gate code 4471 EW-BOTH." }, { key: "k2", text: "Cafe pastries." }, { key: "k3", text: "x".repeat(70_000) }, { key: "k4", text: "refuse me" }],
    isRefusal: (e) => e?.message === "refused",
    decide: async ({ state }) => {
      states.push(state);
      if (state.memory === "refuse me") throw new Error("refused");
      const both = state.memory.includes("EW-BOTH");
      return { answers: { used: { type: "noul", value: both, probability: 0.95, certain: true }, depended: { type: "noul", value: both, probability: 0.95, certain: true }, contradicted: { type: "noul", value: false, probability: 0.95, certain: true } }, requests: 1 };
    },
  });
  if (out.map((o) => o.outcome).join() !== "used,not_used,not_used,refused") bad.push("U7 outcomes: " + out.map((o) => o.outcome));
  if (states.some((s) => Object.keys(s).sort().join() !== "memory,owner_message,reply") || states.some((s) => s.memory.includes("Cafe") && s.memory.includes("4471"))) bad.push("U7 each request holds only its own memory");
}

// U8. Settings.
if (experientialWeightingOn(undefined) || experientialWeightingOn({ memory: { experientialWeighting: {} } }) || experientialWeightingSettings({ routing: { backgroundDecisionModel: "x/y" } }).on) bad.push("U8 the use check should be off by default");
if (!isAdvancedChange("memory.experientialWeighting.enabled", { memory: { experientialWeighting: { enabled: true } } }, {})) bad.push("U8 turning the use check on should need the permission");
if (isAdvancedChange("memory.experientialWeighting.enabled", { memory: { experientialWeighting: { enabled: false } } }, { memory: { experientialWeighting: { enabled: true } } })) bad.push("U8 off should be free");
if (isAdvancedChange("memory.experientialWeighting.agentFeedback", { memory: { experientialWeighting: { agentFeedback: false } } }, {}) || isAdvancedChange("memory.experientialWeighting.readCounts", { memory: { experientialWeighting: { readCounts: true } } }, { memory: { experientialWeighting: { readCounts: false } } })) bad.push("U8 the default-on writers should be free to switch");

// U9. memory_feedback's gate and refusals; a read's owner rule.
{
  const events = [];
  const turnFor = (over = {}) => ({
    config: { routing: { mode: "pi-session" } }, mode: "pi-session", audience: "owner", delegateChild: false, rewindRequested: false, consoleOwner: true,
    entries: [{ id: "u-1", role: "user", text: "That rule kept me from a mistake.", source: { substrate: "openai" } }],
    sessionKey: consoleConversationSessionKey("admin-a", "conv-u9"), agentId: "default", runId: "run-1", ...over,
  });
  const KEY_A = consoleUserOwnerKey("admin-a");
  const KEY_B = consoleUserOwnerKey("admin-b");
  const deps = { appendEvent: (e) => events.push(e), paths, callerKey: KEY_A };
  const offered = (over) => memoryFeedbackToolForTurn(turnFor(over), deps).map((t) => t.name).join();
  if (offered({}) !== "memory_feedback") bad.push("U9 the owner's own Console turn should get the tool");
  for (const [label, over] of [["a bare service-token caller", { consoleOwner: false }], ["a delegated child", { delegateChild: true }], ["a non-owner", { audience: "non_owner" }], ["a tenant", { audience: "tenant" }], ["a scoped run", { scope: { tenant: "t1" } }], ["an edit or regenerate", { rewindRequested: true }], ["a connector", { entries: [{ id: "u-1", role: "user", text: "hi", source: { substrate: "connector:telegram" } }] }], ["switched off", { config: { routing: { mode: "pi-session" }, memory: { experientialWeighting: { agentFeedback: false } } } }], ["the agent's saves switched off", { config: { routing: { mode: "pi-session" }, memory: { agentSaves: { enabled: false } } } }], ["no extensions", { config: { routing: { mode: "pi-session", pi: { noExtensions: true } } } }]]) {
    if (offered(over)) bad.push(`U9 ${label} should not get the tool`);
  }
  // Who the turn is for comes from the caller key (the Console admin's forwarded id), never the session key.
  const call = async (callerKey, params, sessionKey = consoleConversationSessionKey("admin-x", `conv-${Math.random()}`)) => (await memoryFeedbackToolForTurn(turnFor({ sessionKey }), { ...deps, callerKey })[0].execute("tc-1", params));
  const unknown = await call(KEY_B, { memoryId: "memory:memory/does-not-exist.md", outcome: "helped" });
  const adminBTry = await call(KEY_B, { memoryId: ids[1], outcome: "prevented" });
  if (unknown.details.reason !== "unknown_memory" || adminBTry.details.reason !== "unknown_memory" || unknown.content[0].text !== adminBTry.content[0].text) bad.push("U9 an unknown memory and another person's should be refused alike: " + JSON.stringify([unknown.content[0].text, adminBTry.content[0].text]));
  // A session key shaped like admin A's (a caller can choose metadata.sessionKey) doesn't make admin B the owner.
  const spoof = await call(KEY_B, { memoryId: ids[1], outcome: "prevented" }, adminAKey);
  if (spoof.details.reason !== "unknown_memory") bad.push("U9 a session key naming admin A should not let admin B bump A's memory: " + JSON.stringify(spoof.details));
  const before = readExperientialFields(r(ids[1]), { paths });
  const ownA = await call(KEY_A, { memoryId: ids[1], outcome: "prevented" });
  const after = readExperientialFields(r(ids[1]), { paths });
  if (ownA.details.outcome !== "applied" || (after.prevented ?? 0) !== (before.prevented ?? 0) + 1) bad.push("U9 admin A's own memory: " + JSON.stringify(ownA.details));
  const badOutcome = await call(KEY_A, { memoryId: ids[1], outcome: "great" });
  if (badOutcome.details.reason !== "bad_outcome") bad.push("U9 a bad outcome");
  // At most 4 calls a turn: the fifth is refused whatever it names.
  const tool = memoryFeedbackToolForTurn(turnFor({ sessionKey: consoleConversationSessionKey("admin-a", "conv-cap4") }), deps)[0];
  const five = [];
  for (let i = 0; i < 5; i += 1) five.push((await tool.execute(`tc-${i}`, { memoryId: ids[0], outcome: "helped" })).details);
  if (five[4].reason !== "over_cap" || five.slice(0, 4).some((d) => d.reason === "over_cap")) bad.push("U9 the per-turn cap of 4: " + JSON.stringify(five));
  if (events.some((e) => JSON.stringify(e).includes("harbor"))) bad.push("U9 an event holds memory text");
  if (countMemoryRead({ config: undefined, sessionKey: consoleConversationSessionKey("admin-b", "c2"), callerKey: KEY_B, documentId: ids[1], paths }) !== "not_weightable") bad.push("U9 admin B's read of admin A's memory should not count");
  if (countMemoryRead({ config: undefined, sessionKey: adminAKey, callerKey: "install-owner", documentId: ids[1], paths }) !== "not_weightable") bad.push("U9 a service-token read of admin A's memory should not count, whatever the session key");
  if (countMemoryRead({ config: undefined, sessionKey: adminAKey, callerKey: KEY_A, documentId: ids[1], paths }) !== "counted") bad.push("U9 admin A's read of their memory should count");
  if (countMemoryRead({ config: { memory: { experientialWeighting: { readCounts: false } } }, sessionKey: adminAKey, callerKey: KEY_A, documentId: ids[0], paths }) !== "off") bad.push("U9 readCounts false");
  // A delegated child counts in its parent's conversation: the parent and two children make one bump.
  const parentKey = consoleConversationSessionKey("admin-a", "conv-delegate");
  const hitsBefore = readExperientialFields(r(ids[0]), { paths }).hits ?? 0;
  const results = [parentKey, `${parentKey}:mindstone-delegate:c1-research`, `${parentKey}:mindstone-delegate:c2-draft`].map((sessionKey) => countMemoryRead({ config: undefined, sessionKey, callerKey: KEY_A, documentId: ids[0], paths }));
  if (results.join() !== "counted,capped,capped" || (readExperientialFields(r(ids[0]), { paths }).hits ?? 0) !== hitsBefore + 1) bad.push("U9 a parent and its delegated children should make one bump: " + results);
  const statement = toolsStatement(["memory_feedback", "mindstone_memory_read"]);
  if (!statement.includes("- memory_feedback: prevented only when you can name the wrong thing you would have done") || !statement.includes("Never ask the user; never call it for a thanks.") || !statement.includes("not when just mentioned")) bad.push("U9 the when-to-use line");
}

// U10. The weight log.
{
  const lines = logLines();
  const allowed = new Set(["ts", "memoryId", "chunkId", "source", "turnId", "changes", "reason", "answers", "definitionHash"]);
  if (lines.length < 8) bad.push(`U10 too few log lines: ${lines.length}`);
  for (const l of lines) {
    if (Object.keys(l).some((k) => !allowed.has(k)) || !["owner", "agent", "auto"].includes(l.source) || !l.ts || !l.memoryId || !l.changes || Object.keys(l.changes).length === 0) bad.push("U10 a log line: " + JSON.stringify(l));
  }
  const raw = fs.readFileSync(experientialLogPath(paths), "utf8");
  for (const word of ["harbor", "Harbor", "Quay", "Lantern", "Pier", "Dock", "Buoy", "mistake", "4471", "blue box"]) if (raw.includes(word)) bad.push(`U10 the log holds text: ${word}`);
  const reasons = new Set(lines.map((l) => l.reason).filter(Boolean));
  if (!reasons.has("memory_read") || !lines.some((l) => l.source === "agent" && l.changes.prevented?.delta === 1) || !lines.some((l) => l.source === "owner" && l.changes.half_life_days?.value === 365)) bad.push("U10 sources and reasons: " + JSON.stringify([...reasons]));
  const recent = recentWeightChanges([ids[0]], { paths, limit: 2 }).get(ids[0]) ?? [];
  if (recent.length !== 2 || recent[0].ts < recent[1].ts) bad.push("U10 recent changes, newest first");
}

// U11. The probe set.
{
  const set = JSON.parse(fs.readFileSync("scripts/probe-sets/experiential-weighting.json", "utf8"));
  const kinds = new Set();
  for (const c of set.cases) {
    if (!c.id || !c.owner || !c.reply || !c.memory?.text || typeof c.used !== "boolean" || typeof c.depended !== "boolean" || !c.kind || !c.why) bad.push(`U11 case ${c.id} is malformed`);
    kinds.add(c.kind);
  }
  if (set.cases.length < 40) bad.push(`U11 the set has ${set.cases.length} cases`);
  for (const k of ["restated", "ignored", "other-memory", "contradicted", "generic", "tone-only"]) if (!kinds.has(k)) bad.push(`U11 no ${k} case`);
  if (new Set(set.cases.map((c) => c.id)).size !== set.cases.length) bad.push("U11 a repeated id");
}

// U12. The person's own helped and prevented (#188): source owner with its reason, last_applied, the owner's own caps.
{
  const { recordOwnerFeedback, ExperientialStoreError } = core;
  const ID = "memory:memory/ew-owner-u12.md";
  const file = write("memory/ew-owner-u12.md", "---\nname: Owner mark\n---\n\nOwner mark note EW-U12.\n");
  const memory = resolveWeightableMemories([ID], { paths }).get(ID);
  const before = fs.readFileSync(file, "utf8");
  const n0 = logLines().length;
  const t0 = new Date("2026-12-10T10:00:00.000Z");
  const h1 = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o1", paths, now: t0 });
  const f1 = readExperientialFields(memory, { paths });
  const l1 = logLines().slice(n0);
  if (!h1.applied || h1.capped || f1.hits !== 1 || f1.prevented !== undefined || f1.last_applied !== t0.toISOString() || bodyOf(fs.readFileSync(file, "utf8")) !== bodyOf(before)) bad.push("U12 helped should give hits +1 and last_applied, the body unchanged: " + JSON.stringify([h1, f1]));
  if (l1.length !== 1 || l1[0].memoryId !== ID || l1[0].source !== "owner" || l1[0].reason !== "owner_helped" || l1[0].changes.hits?.delta !== 1 || l1[0].changes.hits?.total !== 1 || l1[0].changes.last_applied?.value !== t0.toISOString() || l1[0].changes.prevented || "turnId" in l1[0]) bad.push("U12 helped's log line: " + JSON.stringify(l1));
  // The same conversation and UTC day: capped, nothing written.
  const raw2 = fs.readFileSync(file, "utf8");
  const n2 = logLines().length;
  const h2 = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o1", paths, now: new Date("2026-12-10T18:00:00.000Z") });
  if (h2.applied || !h2.capped || fs.readFileSync(file, "utf8") !== raw2 || logLines().length !== n2) bad.push("U12 a second helped in the conversation that day should be capped: " + JSON.stringify(h2));
  // Another conversation, and the next UTC day, each apply.
  const h3 = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o2", paths, now: new Date("2026-12-10T19:00:00.000Z") });
  const h4 = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o1", paths, now: new Date("2026-12-11T09:00:00.000Z") });
  if (!h3.applied || !h4.applied || readExperientialFields(memory, { paths }).hits !== 3) bad.push("U12 another conversation or the next day should apply: " + JSON.stringify(readExperientialFields(memory, { paths })));
  // prevented: +1 with its own reason and its own cap.
  const p1 = recordOwnerFeedback({ memory, outcome: "prevented", conversationKey: "conv-o1", paths, now: new Date("2026-12-11T10:00:00.000Z") });
  const p2 = recordOwnerFeedback({ memory, outcome: "prevented", conversationKey: "conv-o1", paths, now: new Date("2026-12-11T11:00:00.000Z") });
  const fp = readExperientialFields(memory, { paths });
  const lp = logLines().filter((l) => l.memoryId === ID && l.reason === "owner_prevented");
  if (!p1.applied || p2.applied || !p2.capped || fp.prevented !== 1 || fp.hits !== 3 || fp.last_applied !== "2026-12-11T10:00:00.000Z") bad.push("U12 prevented and its cap: " + JSON.stringify([p1, p2, fp]));
  if (lp.length !== 1 || lp[0].source !== "owner" || lp[0].changes.prevented?.delta !== 1 || lp[0].changes.prevented?.total !== 1 || lp[0].changes.hits) bad.push("U12 prevented's log line: " + JSON.stringify(lp));
  // The owner's caps are their own: a memory read and the agent's feedback earlier in the conversation that day don't
  // use up the person's click, and the person's click doesn't use up the agent's.
  {
    const conv = "conv-o3";
    const at = (h) => new Date(`2026-12-12T0${h}:00:00.000Z`);
    const read = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: conv, paths, now: at(1) });
    const agentHelped = recordAgentFeedback({ memory, outcome: "helped", conversationKey: conv, paths, now: at(2) });
    const ownHelped = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: conv, paths, now: at(3) });
    const agentPrevented = recordAgentFeedback({ memory, outcome: "prevented", conversationKey: conv, paths, now: at(4) });
    const ownPrevented = recordOwnerFeedback({ memory, outcome: "prevented", conversationKey: conv, paths, now: at(5) });
    const f = readExperientialFields(memory, { paths });
    if (!read.applied || agentHelped.applied || !ownHelped.applied || !agentPrevented.applied || !ownPrevented.applied || f.hits !== 5 || f.prevented !== 3) bad.push("U12 the owner's caps should be apart from the read, agent and use-check caps: " + JSON.stringify({ read: read.applied, agentHelped: agentHelped.applied, ownHelped: ownHelped.applied, agentPrevented: agentPrevented.applied, ownPrevented: ownPrevented.applied, f }));
  }
  // The other direction: the person's clicks first leave the read (the use cap, which the use check shares) and the
  // agent's prevented applying in that conversation that day, and, in another, the agent's helped.
  {
    const conv = "conv-o3b";
    const at = (h) => new Date(`2026-12-13T0${h}:00:00.000Z`);
    const ownHelped = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: conv, paths, now: at(1) });
    const ownPrevented = recordOwnerFeedback({ memory, outcome: "prevented", conversationKey: conv, paths, now: at(2) });
    const read = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: conv, paths, now: at(3) });
    const agentPrevented = recordAgentFeedback({ memory, outcome: "prevented", conversationKey: conv, paths, now: at(4) });
    const ownHelped2 = recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o3c", paths, now: at(5) });
    const agentHelped2 = recordAgentFeedback({ memory, outcome: "helped", conversationKey: "conv-o3c", paths, now: at(6) });
    if (!ownHelped.applied || !ownPrevented.applied || !read.applied || !agentPrevented.applied || !ownHelped2.applied || !agentHelped2.applied) bad.push("U12 the person's clicks first should leave the read and the agent's calls applying: " + JSON.stringify({ ownHelped: ownHelped.applied, ownPrevented: ownPrevented.applied, read: read.applied, agentPrevented: agentPrevented.applied, ownHelped2: ownHelped2.applied, agentHelped2: agentHelped2.applied }));
  }
  // A chunk id is logged as the chunk; a sidecar memory (a local document) keeps its counts in the sidecar.
  {
    const localCfg = { memory: { localDocuments: [{ id: "ew-owner-local", kind: "custom", title: "Local", text: "Owner local note." }] } };
    const local = resolveWeightableMemories(["ew-owner-local"], { config: localCfg, paths }).get("ew-owner-local");
    const n = logLines().length;
    const lr = recordOwnerFeedback({ memory: local, outcome: "prevented", conversationKey: "conv-o4", chunkId: "ew-owner-local#1", paths });
    const line = logLines().slice(n)[0];
    if (!lr.applied || JSON.parse(fs.readFileSync(experientialStatePath(paths), "utf8")).memories["ew-owner-local"]?.fields?.prevented !== 1 || line?.chunkId !== "ew-owner-local#1" || line?.reason !== "owner_prevented") bad.push("U12 a sidecar memory and a chunk id: " + JSON.stringify([lr, line]));
  }
  // An unreadable weights state refuses the write and leaves the file as it was.
  {
    const good = fs.readFileSync(experientialStatePath(paths), "utf8");
    fs.writeFileSync(experientialStatePath(paths), "{ not json");
    let refusedStore = false;
    try { recordOwnerFeedback({ memory, outcome: "helped", conversationKey: "conv-o5", paths }); } catch (error) { refusedStore = error instanceof ExperientialStoreError; }
    if (!refusedStore || fs.readFileSync(experientialStatePath(paths), "utf8") !== "{ not json") bad.push("U12 an unreadable state should refuse the owner's mark");
    fs.writeFileSync(experientialStatePath(paths), good);
  }
  // The memory_tool_found event (what the agent's search or read brought up) is bookkeeping: never in the recall index.
  {
    const { lookupSqliteMemorySource } = core;
    const foundFile = "ew-owner-found.jsonl";
    const key = consoleConversationSessionKey("admin-a", "conv-found");
    const found = [
      { id: "f-u1", role: "user", text: "Find the pelican note.", sessionKey: key, timestamp: "2026-01-02T00:00:00.000Z", source: { substrate: "openai" }, metadata: { ownerTurn: true } },
      { id: "f-e1", role: "event", text: "The agent's memory search brought up 1 memory id(s).", sessionKey: key, timestamp: "2026-01-02T00:00:01.000Z", source: { substrate: "openai" }, metadata: { event: "memory_tool_found", tool: "search", ids: ["memory:memory/ew-shared.md#0"] } },
    ];
    fs.writeFileSync(path.join(paths.transcriptDir, foundFile), found.map((e) => JSON.stringify(e)).join("\n") + "\n");
    indexSqliteMemorySources({ config: { memory: { vectorStore: "sqlite-vec" } }, paths, transcriptFile: foundFile });
    if (!lookupSqliteMemorySource(`transcript:${foundFile}:f-u1`, paths) || lookupSqliteMemorySource(`transcript:${foundFile}:f-e1`, paths)) bad.push("U12 memory_tool_found should be left out of the recall index (the user entry in)");
  }
}

// U13. The recall test, recency held equal (#188): two memories equal in every field, last_applied pinned; the person's
// mark is written at that same instant, so last_applied stays equal and only the count can move the rank.
{
  const { recordOwnerFeedback } = core;
  // Pinned in the future: the ranker's age clamps at 0, so both get exactly the full recency whatever the clock reads
  // while ranking (a past instant would age each hit by its own Date.now(), a few ms apart, and break the tie).
  const T = "2099-01-01T00:00:00.000Z";
  const ranked = async (query) => {
    const docs = discoverFileMemoryDocuments({ paths }).filter((d) => d.id.startsWith(`memory:${rankDir}/`));
    const result = await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: query }], provider: createLocalMemoryRecallProvider(docs), config: { minScore: 0.05, maxResults: 8, maxPromptTokens: 4000 } });
    return (result?.hits ?? []).map((h) => ({ name: h.sourceId.replace(`memory:${rankDir}/`, "").replace(".md", ""), score: h.score, scri: h.metadata?.scri }));
  };
  for (const [label, words, outcome, slug] of [["U13a helped", "Kestrel bellows lanyard", "helped", "kb"], ["U13b prevented", "Osprey quarry tether", "prevented", "oq"]]) {
    const plainName = `e-own-${slug}-alpha`;
    const targetName = `v-own-${slug}-omega`;
    write(`${rankDir}/${plainName}.md`, `---\nhits: 0\nprevented: 0\nlast_applied: ${T}\n---\n\n${words} alpha.\n`);
    write(`${rankDir}/${targetName}.md`, `---\nhits: 0\nprevented: 0\nlast_applied: ${T}\n---\n\n${words} omega.\n`);
    const query = words.toLowerCase();
    const pick = (list) => [list.findIndex((h) => h.name === plainName), list.findIndex((h) => h.name === targetName)];
    const before = await ranked(query);
    const [bp, bt] = pick(before);
    if (bp < 0 || bt < 0 || before[bp].scri?.providerScore !== before[bt].scri?.providerScore || before[bp].score !== before[bt].score || !(before[bt].score < 1) || !(bp < bt)) bad.push(`${label} the precondition (equal in every field, so the tie puts the plain one first): ` + JSON.stringify(before));
    const plain = resolveWeightableMemories([`memory:${rankDir}/${plainName}.md`], { paths }).get(`memory:${rankDir}/${plainName}.md`);
    const target = resolveWeightableMemories([`memory:${rankDir}/${targetName}.md`], { paths }).get(`memory:${rankDir}/${targetName}.md`);
    const result = recordOwnerFeedback({ memory: target, outcome, conversationKey: `conv-${slug}`, paths, now: new Date(T) });
    const ft = readExperientialFields(target, { paths });
    const fpl = readExperientialFields(plain, { paths });
    const counted = outcome === "helped" ? ft.hits === 1 && ft.prevented === 0 : ft.prevented === 1 && ft.hits === 0;
    if (!result.applied || !counted || ft.last_applied !== T || fpl.last_applied !== T) bad.push(`${label} the write (the count, last_applied pinned): ` + JSON.stringify([ft, fpl]));
    const after = await ranked(query);
    const [ap, at] = pick(after);
    if (ap < 0 || at < 0 || !(at < ap) || after[at].scri?.recencyBoost !== after[ap].scri?.recencyBoost || !(after[at].score < 1)) bad.push(`${label} the count alone should move the target ahead, recency equal: ` + JSON.stringify(after));
    const boostOk = outcome === "helped" ? after[at]?.scri?.usageBoost > 0 && after[at]?.scri?.preventedBoost === 0 : after[at]?.scri?.preventedBoost > 0 && after[at]?.scri?.usageBoost === 0;
    if (!boostOk) bad.push(`${label} the boost that moved it: ` + JSON.stringify(after[at]?.scri));
  }
}

fs.rmSync(unitRoot, { recursive: true, force: true });
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# U14. No agent tool reaches the owner source (#188): a source scan of packages/*/src, then its own rows on seeded
# copies (each must fail, by name). A tripwire for the common way a tool would be wired to the owner's writer, not a
# proof: a writer reached another way (a new alias, a computed name) is outside what it sees.
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import path from "node:path";
const files = new Map();
const walk = (dir) => { for (const name of fs.readdirSync(dir).sort()) { const p = path.join(dir, name); if (fs.statSync(p).isDirectory()) walk(p); else if (/\.(ts|mts|cts|js|mjs|cjs)$/.test(name) && !name.endsWith(".d.ts")) files.set(path.relative("packages", p), fs.readFileSync(p, "utf8")); } };
for (const pkg of fs.readdirSync("packages").sort()) if (fs.existsSync(path.join("packages", pkg, "src"))) walk(path.join("packages", pkg, "src"));
const CORE = "mindstone-core/src/memory/experiential-weights.ts";
const ROUTES = "mindstone-gateway/src/agent-data-routes.ts";
// Code only: comments are left out of the counts (a comment naming a writer wires nothing).
const code = (text) => text.replace(/\/\*[\s\S]*?\*\//g, "").replace(/(^|[^:"'`])\/\/[^\n]*/g, "$1");
const count = (text, re) => (code(text).match(re) ?? []).length;
const exactly = (map, re, want, what) => {
  const got = {};
  for (const [name, text] of map) { const n = count(text, re); if (n) got[name] = n; }
  return JSON.stringify(got) === JSON.stringify(want) ? undefined : `${what}: ${JSON.stringify(got)}, allowed ${JSON.stringify(want)}`;
};
function wiring(map) {
  // (a) The owner's writer: defined in core, called from the owner's route body only.
  const a = exactly(map, /\brecordOwnerFeedback\b/g, { [CORE]: 1, [ROUTES]: 3 }, "(a) recordOwnerFeedback is referenced outside the owner's route");
  if (a) return a;
  // (b) The owner source is written by the owner's settings and the owner's marks, in core, and nowhere else.
  const b = exactly(map, /source: "owner"/g, { [CORE]: 2 }, '(b) source: "owner" is written outside the two owner writers');
  if (b) return b;
  const chunks = code(map.get(CORE)).split("\nexport function ").slice(1);
  const writers = chunks.filter((chunk) => chunk.split("\nexport ")[0].includes('source: "owner"')).map((chunk) => chunk.slice(0, chunk.indexOf("(")));
  if (writers.sort().join() !== "recordOwnerFeedback,setMemoryWeightSettings") return `(b) source: "owner" is written by ${JSON.stringify(writers)}`;
  // (c) The owner's route body is mounted by the admin route and the User-agent route only.
  const c = exactly(map, /\bmemoryFeedbackAnswer\b/g, { [ROUTES]: 1, "mindstone-gateway/src/index.ts": 2, "mindstone-gateway/src/user-api.ts": 2 }, "(c) memoryFeedbackAnswer is referenced outside its two mounts");
  if (c) return c;
  // (d) No file that defines a tool names the owner's writers or route body.
  for (const [name, text] of map) {
    if (!(text.includes("execute: async (toolCallId") || text.includes("MemoryToolDefinition"))) continue;
    for (const banned of ["recordOwnerFeedback", "setMemoryWeightSettings", "memoryFeedbackAnswer", "agent-data-routes"]) if (text.includes(banned)) return `(d) ${name} defines a tool and names ${banned}`;
  }
  return undefined;
}
const failure = wiring(files);
if (failure) { console.error(`FAIL U14 ${failure}`); process.exit(1); }
// The guard's own rows: each seeds one wiring into a copy; the scan must fail on it, naming its rule.
const seed = (file, from, to) => {
  const copy = new Map(files);
  if (to === undefined) { copy.set(file, from); return copy; }
  if (copy.get(file).split(from).length !== 2) return `the anchor isn't in ${file} once`;
  copy.set(file, copy.get(file).replace(from, to));
  return copy;
};
const SEEDS = [
  ["U14-S1 the agent's memory_feedback calls the owner's writer", seed("mindstone-gateway/src/experiential-weighting.ts", "        result = recordAgentFeedback({", "        result = recordOwnerFeedback({"), "(a)"],
  ["U14-S2 the agent's writer logs the owner source", seed(CORE, '{ paths, state, source: "agent", now,', '{ paths, state, source: "owner", now,'), "(b)"],
  ["U14-S3 a new tool file mounts the owner's route body", seed("mindstone-gateway/src/seed-tool.ts", 'import { memoryFeedbackAnswer } from "./agent-data-routes.js";\nexport const tool = { execute: async (toolCallId: string) => memoryFeedbackAnswer },\n'), "(c)"],
  ["U14-S4 a tool file names the owner's settings writer", seed("mindstone-gateway/src/todo-tool.ts", `${files.get("mindstone-gateway/src/todo-tool.ts")}\nvoid setMemoryWeightSettings;\n`), "(d)"],
  ["U14-S5 the owner source written in the gateway", seed("mindstone-gateway/src/seed-source.ts", 'export const line = { source: "owner" };\n'), "(b)"],
];
for (const [label, copy, rule] of SEEDS) {
  if (typeof copy === "string") { console.error(`FAIL ${label}: ${copy}`); process.exit(1); }
  const got = wiring(copy);
  if (!got || !got.startsWith(rule)) { console.error(`FAIL ${label}: the guard let it through (${JSON.stringify(got)})`); process.exit(1); }
}
console.log(`U14 ok (no tool reaches the owner source; ${SEEDS.length} seeded wirings caught by rule)`);
JS

# U11 (continued): probe-decision.mjs --set against stubs that answer from the gold labels.
probe_failed=""
node --input-type=module >"${TEMP_RUNTIME}/gold.json" <<'JS' &
import fs from "node:fs";
import { startSystemOneStub } from "./scripts/stub-systemone.mjs";
import { recallCandidateMemoryText } from "./packages/mindstone-core/dist/index.js";
const set = JSON.parse(fs.readFileSync("scripts/probe-sets/experiential-weighting.json", "utf8"));
const gold = new Map(set.cases.map((c) => [recallCandidateMemoryText(c.memory.text, c.memory.title), c]));
const firstNotUsed = set.cases.find((c) => !(c.used && c.depended));
const { port } = await startSystemOneStub({
  needs: (id) => ({ used: ["owner_message", "memory", "reply"], depended: ["owner_message", "memory", "reply"], contradicted: ["owner_message", "memory"] })[id],
  answer: ({ model, state, id }) => {
    const c = gold.get(state.memory);
    if (!c) return { noul: 0.5 };
    // "spoil": one case that is not a use answered as a certain use (a false use).
    if (model === "spoil" && c === firstNotUsed && id !== "contradicted") return { noul: 0.97 };
    const v = id === "used" ? c.used : id === "depended" ? c.depended : Boolean(c.contradicted);
    return { noul: v ? 0.97 : 0.03 };
  },
  isDecisionModel: () => true,
});
process.stdout.write(JSON.stringify({ port }) + "\n");
JS
gold_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/gold.json" ]] && break; sleep 0.1; done
GOLD_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/gold.json")"
if ! node scripts/probe-decision.mjs --base "http://127.0.0.1:${GOLD_PORT}" --model gold --definition experiential-weighting --set scripts/probe-sets/experiential-weighting.json >"${TEMP_RUNTIME}/probe-gold.txt" 2>&1; then
  echo "FAIL U11 the gold stub should pass the probe set:"; tail -n 12 "${TEMP_RUNTIME}/probe-gold.txt"; probe_failed=1
fi
grep -q "false uses 0 of" "${TEMP_RUNTIME}/probe-gold.txt" || { echo "FAIL U11 the gold summary"; tail -n 8 "${TEMP_RUNTIME}/probe-gold.txt"; probe_failed=1; }
if node scripts/probe-decision.mjs --base "http://127.0.0.1:${GOLD_PORT}" --model spoil --definition experiential-weighting --set scripts/probe-sets/experiential-weighting.json >"${TEMP_RUNTIME}/probe-spoil.txt" 2>&1; then
  echo "FAIL U11 a stub with one false use should fail the probe set"; probe_failed=1
fi
grep -q "false uses 1 of" "${TEMP_RUNTIME}/probe-spoil.txt" && grep -q "FALSE USE" "${TEMP_RUNTIME}/probe-spoil.txt" || { echo "FAIL U11 the spoiled summary should count one false use"; tail -n 8 "${TEMP_RUNTIME}/probe-spoil.txt"; probe_failed=1; }
kill "${gold_pid}" >/dev/null 2>&1 || true; wait "${gold_pid}" 2>/dev/null || true; gold_pid=""

if [[ "${EW_UNITS_ONLY:-}" == "1" ]]; then
  if [[ -n "${units_failed}" || -n "${probe_failed}" ]]; then echo "FAIL: unit checks (see above)" >&2; exit 1; fi
  echo "Experiential weighting smoke test passed."
  exit 0
fi

# --- Gateway.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
export STUB_EW_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_EW_RECORD}"
node scripts/stub-experiential-weighting.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const a = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] }, { replace: true });
if (!a.wrote) { console.error("could not register the stub provider"); process.exit(1); }'
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "EW_TOKEN" }, admin: { tokenEnv: "EW_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/chat", backgroundDecisionModel: "stub/decider", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/chat" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
c.memory = { ...(c.memory ?? {}), autoRecall: true, vectorStore: "memory", files: { enabled: true }, index: { enabled: false }, recall: { minScore: 0.05, maxResults: 8, maxPromptTokens: 4000 } };
delete c.memory.embeddingProvider; delete c.memory.experientialWeighting; delete c.memory.localDocuments;
fs.writeFileSync(p, JSON.stringify(c, null, 2));
const mem = root + "/mindstone/memory";
fs.mkdirSync(mem, { recursive: true });
const files = {
  "ew-a-plain.md": "---\nname: Plain marina note\n---\n\nMarina slip number plain EW-NONE.\n",
  "ew-z-target.md": "---\nname: Target marina note\n---\n\nMarina slip number target EW-NONE.\n",
  "ew-use-both.md": "Glacier trail both EW-BOTH.\n",
  "ew-use-usedonly.md": "Glacier trail usedonly EW-USEDONLY.\n",
  "ew-use-deponly.md": "Glacier trail deponly EW-DEPONLY.\n",
  "ew-use-unsure.md": "Glacier trail unsure EW-UNSURE.\n",
  "ew-use-err.md": "Glacier trail err EW-ERR.\n",
  // Found only by the manual search tool (auto-recall is off for that turn): never gets a last recall.
  "ew-walrus.md": "Walrus colony notes.\n",
  // The reference battery end to end: hits 2400 (used now) against a memory the agent marks prevented.
  "ew-ferry-a-odometer.md": "---\nhits: 2400\nlast_applied: " + new Date().toISOString() + "\n---\n\nFerry ramp code odometer.\n",
  "ew-ferry-z-authority.md": "Ferry ramp code authority.\n",
  // The person marks (#188): two pairs equal but for one word, last_applied pinned in the future on both (the age
  // clamps at 0, so both get the full recency; the route writes now, which can only lower the recency of the target).
  "ew-own-a-bell.md": "---\nlast_applied: 2099-01-01T00:00:00.000Z\n---\n\nHeron bell tower alpha.\n",
  "ew-own-z-bell.md": "---\nlast_applied: 2099-01-01T00:00:00.000Z\n---\n\nHeron bell tower omega.\n",
  "ew-own-a-quarry.md": "---\nlast_applied: 2099-01-01T00:00:00.000Z\n---\n\nIbis quarry ledge alpha.\n",
  "ew-own-z-quarry.md": "---\nlast_applied: 2099-01-01T00:00:00.000Z\n---\n\nIbis quarry ledge omega.\n",
  // Found by the search or read tools only (auto-recall off for those turns).
  "ew-own-found.md": "Pelican dock ladder note.\n",
  // A shared memory recalled beside the learned memory of the install.
  "ew-own-workshop.md": "The workshop key has a spare copy.\n",
};
for (const [name, text] of Object.entries(files)) fs.writeFileSync(mem + "/" + name, text);'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
import { runtimePathsFromEnv, parseMarkdown, experientialLogPath, EXPERIENTIAL_WEIGHTING_DEFINITION } from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const paths = runtimePathsFromEnv();
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
const auth = { authorization: `Bearer ${process.env.EW_TOKEN}` };
const adminAs = (user) => ({ ...auth, "x-mindstone-admin-token": process.env.EW_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": user, "content-type": "application/json" });
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const records = () => fs.readFileSync(process.env.STUB_EW_RECORD, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const logLines = () => fs.existsSync(experientialLogPath(paths)) ? fs.readFileSync(experientialLogPath(paths), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
const memFile = (name) => path.join(paths.memoryDir, name);
const fm = (name) => parseMarkdown(fs.readFileSync(memFile(name), "utf8")).frontmatter;
let n = 0;
async function chat(text, { user = "admin-a", role = "admin", conv, bare = false, metadata } = {}) {
  n += 1;
  const c = conv ?? `ew-${n}`;
  const before = records().length;
  // bare: the service token alone (no Console headers), the install owner's caller.
  const consoleHeaders = bare ? {} : { "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": c };
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", ...consoleHeaders }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }], ...(metadata ? { metadata } : {}) }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${n}: ${res.status} ${raw.slice(0, 300)}`);
  const sent = records().slice(before);
  const chats = sent.filter((r) => r.role === "chat");
  return { conv: c, sent, checks: sent.filter((r) => r.role === "check"), chats, tools: chats[0]?.tools ?? [], system: chats[0]?.system ?? "", toolMessages: chats.flatMap((x) => x.toolMessages) };
}
const entriesOf = (conv) => {
  const out = [];
  for (const name of fs.readdirSync(paths.transcriptDir)) {
    if (!name.endsWith(".jsonl")) continue;
    for (const line of fs.readFileSync(path.join(paths.transcriptDir, name), "utf8").split("\n").filter(Boolean)) {
      const e = JSON.parse(line);
      if (typeof e.sessionKey === "string" && e.sessionKey.endsWith(`:${conv}`)) out.push(e);
    }
  }
  return out;
};
const eventsOf = (conv, name) => entriesOf(conv).filter((e) => e.metadata?.event === name);
const waitFor = async (pred, ms = 6000) => { const until = Date.now() + ms; while (Date.now() < until) { if (pred()) return true; await sleep(100); } return false; };
const ledger = (purpose) => {
  const db = `${root}/mindstone/usage/usage.sqlite`;
  if (!fs.existsSync(db)) return 0;
  const d = new DatabaseSync(db, { readOnly: true });
  const row = d.prepare("SELECT COUNT(*) AS n FROM usage_calls WHERE purpose = ?").get(purpose);
  d.close();
  return row?.n ?? 0;
};
const weights = (id, user = "admin-a") => fetch(`${process.env.BASE}/admin/memory/weights?id=${encodeURIComponent(id)}`, { headers: adminAs(user) }).then(async (r) => ({ status: r.status, body: await r.json() }));
const settings = (body, user = "admin-a") => fetch(`${process.env.BASE}/admin/memory/settings`, { method: "POST", headers: adminAs(user), body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json() }));
const rankOf = (conv, id) => eventsOf(conv, "memory_recall_injected").at(-1)?.metadata?.hits?.find((h) => h.id === id);
const TARGET = "memory:memory/ew-z-target.md";
const PLAIN = "memory:memory/ew-a-plain.md";

// G1. Default on, the owner's Console turn only.
const g1 = await chat("What is the marina slip number?");
if (!g1.tools.includes("memory_feedback") || !g1.system.includes("- memory_feedback: prevented only when you can name the wrong thing you would have done")) bad.push("G1 an admin's turn should get memory_feedback and its line: " + JSON.stringify(g1.tools));
const g1u = await chat("What is the marina slip number?", { user: "user-d", role: "user" });
if (g1u.tools.includes("memory_feedback")) bad.push("G1 a non-admin's turn should not get memory_feedback");
const r1 = rankOf(g1.conv, TARGET);
const r1p = rankOf(g1.conv, PLAIN);
if (!r1 || !r1p || !(r1.ranking?.rank > r1p.ranking?.rank) || typeof r1.ranking?.similarity !== "number" || !("authorityFactor" in r1.ranking) || r1.ranking.hits !== 0) bad.push("G1 the recall event's ranking fields (target behind plain at first): " + JSON.stringify([r1?.ranking, r1p?.ranking]));
if (!g1.system.includes(`id: ${TARGET}`)) bad.push("G1 the recall prompt should name each memory's id");

// G2. memory_feedback helped: front matter written, body untouched, log source agent, event ids only, capped again.
const bodyBefore = fs.readFileSync(memFile("ew-z-target.md"), "utf8").split("\n---").slice(1).join("\n---");
const g2 = await chat(`What is the marina slip number?\nM-CALL memory_feedback {"memoryId":"${TARGET}","outcome":"helped"}`, { conv: "ew-g2" });
const f2 = fm("ew-z-target.md");
if (f2.hits !== "1" || !f2.last_applied || fs.readFileSync(memFile("ew-z-target.md"), "utf8").split("\n---").slice(1).join("\n---") !== bodyBefore) bad.push("G2 helped should write hits and last_applied only: " + JSON.stringify(f2));
const l2 = logLines().filter((l) => l.memoryId === TARGET);
if (l2.length !== 1 || l2[0].source !== "agent" || l2[0].changes.hits?.delta !== 1 || l2[0].changes.hits?.total !== 1 || !l2[0].changes.last_applied || !l2[0].turnId) bad.push("G2 the log line: " + JSON.stringify(l2));
const e2 = eventsOf("ew-g2", "agent_memory_feedback");
if (e2.length !== 1 || e2[0].metadata.outcome !== "applied" || e2[0].metadata.memoryId !== TARGET || /[Mm]arina/.test(JSON.stringify(e2[0]))) bad.push("G2 the event: " + JSON.stringify(e2));
const g2b = await chat(`Again.\nM-CALL memory_feedback {"memoryId":"${TARGET}","outcome":"helped"}`, { conv: "ew-g2" });
if (fm("ew-z-target.md").hits !== "1" || eventsOf("ew-g2", "agent_memory_feedback").at(-1)?.metadata?.outcome !== "capped") bad.push("G2 a second helped in the conversation should be capped");
const g2p = await chat(`Stopped me.\nM-CALL memory_feedback {"memoryId":"${TARGET}","outcome":"prevented"}`, { conv: "ew-g2" });
if (fm("ew-z-target.md").prevented !== "1") bad.push("G2 prevented: " + JSON.stringify(fm("ew-z-target.md")));
void g2b; void g2p;

// G4. The bump shows in the read-only API and in the next turn's recall event, and moves the rank.
const w4 = await weights(TARGET);
if (w4.status !== 200 || w4.body.weights?.hits !== 1 || w4.body.weights?.prevented !== 1 || !w4.body.recentWeightChanges?.some((c) => c.source === "agent" && c.changes?.hits?.delta === 1)) bad.push("G4 GET /admin/memory/weights: " + JSON.stringify(w4));
if (JSON.stringify(w4.body).includes("arina slip")) bad.push("G4 the weights view holds text");
const g4 = await chat("What is the marina slip number?");
const r4 = rankOf(g4.conv, TARGET);
const r4p = rankOf(g4.conv, PLAIN);
if (r4?.ranking?.hits !== 1 || r4?.ranking?.prevented !== 1 || !r4?.ranking?.lastApplied || !(r4.ranking.rank < r4p?.ranking?.rank)) bad.push("G4 the recall event after the bump (target now ahead): " + JSON.stringify([r4?.ranking, r4p?.ranking]));

// G4b. The reference battery through the agent's tool: prevented=1 still loses to hits=2400, prevented=3 wins.
const ODO = "memory:memory/ew-ferry-a-odometer.md";
const AUTH = "memory:memory/ew-ferry-z-authority.md";
const ferryOrder = async () => { const t = await chat("What is the ferry ramp code?"); const o = rankOf(t.conv, ODO)?.ranking?.rank; const a = rankOf(t.conv, AUTH)?.ranking?.rank; return { o, a }; };
const f0 = await ferryOrder();
if (!(f0.o < f0.a)) bad.push("G4b hits=2400 should lead at first: " + JSON.stringify(f0));
await chat(`Stopped me.\nM-CALL memory_feedback {"memoryId":"${AUTH}","outcome":"prevented"}`, { conv: "ew-ferry-1" });
const f1 = await ferryOrder();
if (fm("ew-ferry-z-authority.md").prevented !== "1" || !(f1.o < f1.a)) bad.push("G4b prevented=1 should still lose to hits=2400: " + JSON.stringify([f1, fm("ew-ferry-z-authority.md")]));
await chat(`Stopped me again.\nM-CALL memory_feedback {"memoryId":"${AUTH}","outcome":"prevented"}`, { conv: "ew-ferry-1" });
if (fm("ew-ferry-z-authority.md").prevented !== "1") bad.push("G4b a second prevented in the same conversation should be capped");
await chat(`Stopped me.\nM-CALL memory_feedback {"memoryId":"${AUTH}","outcome":"prevented"}`, { conv: "ew-ferry-2" });
await chat(`Stopped me.\nM-CALL memory_feedback {"memoryId":"${AUTH}","outcome":"prevented"}`, { conv: "ew-ferry-3" });
const f3 = await ferryOrder();
if (fm("ew-ferry-z-authority.md").prevented !== "3" || !(f3.a < f3.o)) bad.push("G4b prevented=3 should beat hits=2400: " + JSON.stringify([f3, fm("ew-ferry-z-authority.md")]));

// G4c. The last recall: recorded after an auto-recall turn, on the weights view.
await waitFor(() => false, 300);
const w4c = await weights(TARGET);
const lr = w4c.body.weights?.lastRecalled;
if (!lr || typeof lr.at !== "string" || !(lr.rank >= 1) || typeof lr.similarity !== "number" || typeof lr.score !== "number" || Object.keys(lr).sort().join() !== "at,rank,score,similarity") bad.push("G4c the last recall on the weights view: " + JSON.stringify(w4c.body.weights));
// What is recorded is what the turn ranked: one auto-recall turn that also recalls a knowledge-base document and a
// second chunk of the target (a local document standing in for a memory split in two). Each injected memory's last
// recall equals its rank, similarity and score in the turn's recall event; the KB hit is not recorded; the target,
// recalled as two chunks, is recorded once, under its own id, with the better rank.
const KB_DOC = "ew-lr-kb";
const TARGET_PART = `${TARGET}#1`;
const statePathLr = path.join(paths.dataDir, "memory-weights", "state.json");
setConfig((c) => { c.memory.localDocuments = [{ id: KB_DOC, kind: "kb", title: "KB page", text: "Marina slip number knowledge base page." }, { id: TARGET_PART, kind: "custom", title: "Target marina note, part two", text: "Marina slip number target second part." }]; });
const g4rAt = Date.now();
const g4r = await chat("What is the marina slip number?");
setConfig((c) => { delete c.memory.localDocuments; });
await waitFor(() => false, 300);
const injected = eventsOf(g4r.conv, "memory_recall_injected").at(-1)?.metadata?.hits ?? [];
const round4 = (x) => Math.round(x * 1e4) / 1e4;
const targetRanks = injected.filter((h) => h.id === TARGET || h.id === TARGET_PART).map((h) => h.ranking?.rank);
if (!injected.some((h) => h.id === KB_DOC) || targetRanks.length !== 2 || targetRanks[0] === targetRanks[1] || injected.length < 4) bad.push("G4c the precondition: the turn injected the KB page and both parts of the target, at different ranks: " + JSON.stringify(injected.map((h) => [h.id, h.ranking?.rank])));
const lrKeys = Object.keys(JSON.parse(fs.readFileSync(statePathLr, "utf8")).memories);
if (lrKeys.includes(KB_DOC) || lrKeys.includes(TARGET_PART)) bad.push("G4c the KB page and the chunk id should never be sidecar keys: " + JSON.stringify(lrKeys));
const bestOf = new Map();
for (const h of injected) {
  if (h.id === KB_DOC) continue;
  const memoryId = h.id === TARGET_PART ? TARGET : h.id;
  if (!bestOf.has(memoryId) || h.ranking?.rank < bestOf.get(memoryId).ranking?.rank) bestOf.set(memoryId, h);
}
if (bestOf.get(TARGET)?.ranking?.rank !== Math.min(...targetRanks)) bad.push("G4c the target's better rank: " + JSON.stringify(targetRanks));
// Only the memories the caller may weight are recorded (LOG.md, recalled too, is not weighable): at least these two.
const weighable = [];
for (const [memoryId, h] of bestOf) {
  const view = await weights(memoryId);
  if (view.status === 404) {
    if (JSON.stringify(view.body).includes("lastRecalled")) bad.push(`G4c ${memoryId} is not weighable yet shows a last recall`);
    continue;
  }
  weighable.push(memoryId);
  const last = view.body.weights?.lastRecalled;
  const want = { rank: h.ranking?.rank, similarity: round4(h.ranking?.similarity), score: round4(h.score) };
  if (!last || !(Date.parse(last.at) >= g4rAt) || last.rank !== want.rank || last.similarity !== want.similarity || last.score !== want.score) bad.push(`G4c ${memoryId}'s last recall should be this turn's ranking: ` + JSON.stringify({ last, want }));
}
if (!weighable.includes(TARGET) || !weighable.includes(PLAIN)) bad.push("G4c the precondition: the target and the plain note were compared: " + JSON.stringify(weighable));
// Not on the agent's manual search: auto-recall off for that turn, the search finds the walrus note, no last recall.
setConfig((c) => { c.memory.autoRecall = false; });
const g4m = await chat(`Look it up.\nM-CALL mindstone_memory_search {"query":"walrus colony"}`);
setConfig((c) => { c.memory.autoRecall = true; });
await waitFor(() => false, 300);
if (!g4m.toolMessages.some((m) => /Walrus/.test(m))) bad.push("G4c the precondition: the manual search found the walrus note");
if ((await weights("memory:memory/ew-walrus.md")).body.weights?.lastRecalled) bad.push("G4c a manual search should never record a last recall");
// A failure to record never breaks the turn: an unreadable sidecar, an auto-recall turn, a 200 with its recall event.
const goodLr = fs.readFileSync(statePathLr, "utf8");
fs.writeFileSync(statePathLr, "{ broken");
let brokenTurn;
try { brokenTurn = await chat("What is the marina slip number?"); } catch (error) { bad.push("G4c a turn with an unreadable sidecar failed: " + String(error).slice(0, 200)); }
await waitFor(() => false, 300);
// The unreadable file is left as it was, never replaced by a fresh one holding only this turn's recall.
const stateAfterBroken = fs.readFileSync(statePathLr, "utf8");
if (stateAfterBroken !== "{ broken") bad.push("G4c an unreadable sidecar should be left as it was: " + JSON.stringify(stateAfterBroken.slice(0, 120)));
fs.writeFileSync(statePathLr, goodLr);
if (brokenTurn && !eventsOf(brokenTurn.conv, "memory_recall_injected").length) bad.push("G4c the turn with an unreadable sidecar should still recall");

// G3. A read is a use; a read loop in one turn counts once.
const hitsBefore = Number(fm("ew-a-plain.md").hits ?? 0);
await chat(`Read it.\nM-CALLS [["mindstone_memory_read",{"id":"${PLAIN}"}],["mindstone_memory_read",{"id":"${PLAIN}"}],["mindstone_memory_read",{"id":"${PLAIN}"}]]`, { conv: "ew-g3" });
if (Number(fm("ew-a-plain.md").hits ?? 0) !== hitsBefore + 1) bad.push("G3 a read loop should count once: " + JSON.stringify(fm("ew-a-plain.md")));
if (!logLines().some((l) => l.memoryId === PLAIN && l.source === "auto" && l.reason === "memory_read")) bad.push("G3 the read's log line");

// G5. Ownership: admin A's learned memory.
const save = await chat(`My mooring buoy is painted orange.\nM-CALL memory_save {"kind":"fact","quote":"My mooring buoy is painted orange."}`, { conv: "ew-g5" });
const savedEvent = eventsOf("ew-g5", "agent_memory_save").at(-1)?.metadata;
if (savedEvent?.outcome !== "saved") bad.push("G5 the save: " + JSON.stringify(savedEvent) + " " + JSON.stringify(save.toolMessages));
const listA = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-a") }).then((r) => r.json());
const item = listA.items?.find((i) => i.id === savedEvent?.learnedId);
const LEARNED = item?.memoryId;
if (!LEARNED || !LEARNED.startsWith("learned:")) bad.push("G5 admin A's listing should show their memory with its memoryId: " + JSON.stringify(listA.items?.map((i) => i.id)));
const listB = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-b") }).then((r) => r.json());
if (listB.items?.some((i) => i.id === savedEvent?.learnedId)) bad.push("G5 admin B's listing should not show admin A's learned memory");
const adminBTool = await chat(`M-CALL memory_feedback {"memoryId":"${LEARNED}","outcome":"prevented"}`, { user: "admin-b", conv: "ew-g5b" });
const adminBEvent = eventsOf("ew-g5b", "agent_memory_feedback").at(-1)?.metadata;
if (adminBEvent?.outcome !== "refused" || adminBEvent?.reason !== "unknown_memory" || adminBEvent?.memoryId) bad.push("G5 admin B's memory_feedback on admin A's memory: " + JSON.stringify(adminBEvent));
void adminBTool;
const wb = await weights(LEARNED, "admin-b");
const wnone = await weights("memory:memory/no-such-memory.md", "admin-b");
if (wb.status !== 404 || wnone.status !== 404 || wb.body.error !== wnone.body.error) bad.push("G5 admin B's read of admin A's memory should be the unknown 404: " + JSON.stringify([wb, wnone]));
const sb = await settings({ memoryId: LEARNED, evergreen: true }, "admin-b");
if (sb.status !== 404 || sb.body.error !== wnone.body.error || fm(path.relative(paths.memoryDir, path.join(paths.dataDir, LEARNED.slice("learned:".length)))).evergreen !== undefined) bad.push("G5 admin B's settings on admin A's memory: " + JSON.stringify(sb));
const learnedRel = path.relative(paths.memoryDir, path.join(paths.dataDir, LEARNED.slice("learned:".length)));
const adminATool = await chat(`M-CALL memory_feedback {"memoryId":"${LEARNED}","outcome":"prevented"}`, { conv: "ew-g5a" });
void adminATool;
const sa = await settings({ memoryId: LEARNED, evergreen: true, halfLifeDays: 90 });
const fa = fm(learnedRel);
if (sa.status !== 200 || fa.evergreen !== "true" || fa.half_life_days !== "90" || fa.prevented !== "1" || !fa.last_applied) bad.push("G5 admin A's own memory: " + JSON.stringify([sa, fa]));
const listA2 = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-a") }).then((r) => r.json());
const item2 = listA2.items?.find((i) => i.memoryId === LEARNED);
if (item2?.weights?.prevented !== 1 || item2?.weights?.evergreen !== true || !item2?.recentWeightChanges?.some((c) => c.source === "agent" && c.changes?.prevented?.delta === 1) || !item2?.recentWeightChanges?.some((c) => c.source === "owner")) bad.push("G5 admin A's listing shows the weights and changes: " + JSON.stringify(item2));
const badSettings = await settings({ memoryId: LEARNED, halfLifeDays: 0 });
if (badSettings.status !== 400) bad.push("G5 a bad half-life should be a 400");

// G5b. Spoofing and the install's memories.
// Admin B names admin A's session in the body's metadata.sessionKey: still admin B's caller, so A's memory is refused.
const learnedFileRel = path.relative(paths.memoryDir, path.join(paths.dataDir, LEARNED.slice("learned:".length)));
const prevBefore = fm(learnedFileRel).prevented;
const aSession = eventsOf("ew-g5", "agent_memory_save").at(-1)?.sessionKey;
await chat(`M-CALL memory_feedback {"memoryId":"${LEARNED}","outcome":"prevented"}`, { user: "admin-b", conv: "ew-g5spoof", metadata: { sessionKey: aSession } });
const spoofEvents = entriesOf("ew-g5").filter((e) => e.metadata?.event === "agent_memory_feedback");
if (fm(learnedFileRel).prevented !== prevBefore || spoofEvents.some((e) => e.metadata?.outcome === "applied") || !spoofEvents.some((e) => e.metadata?.reason === "unknown_memory")) bad.push("G5b admin B naming admin A's session should not bump A's memory: " + JSON.stringify([aSession, fm(learnedFileRel), spoofEvents.map((e) => e.metadata)]));
// A service-token turn (no Console headers) that reads admin A's memory doesn't count it, and is never offered memory_feedback.
const hitsBefore5 = fm(learnedFileRel).hits;
const bareTurn = await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { bare: true });
if (bareTurn.tools.includes("memory_feedback") || fm(learnedFileRel).hits !== hitsBefore5) bad.push("G5b a service-token read of admin A's memory: " + JSON.stringify([bareTurn.tools, fm(learnedFileRel).hits, hitsBefore5]));
if (!bareTurn.toolMessages.some((m) => /orange/.test(m))) bad.push("G5b the precondition: the service-token turn read the memory");
// Test 1 (service-token spoof): a service-token turn whose metadata.sessionKey names admin A's session reads A's learned
// memory; A's hits stay unchanged (who the turn is for never comes from the session key).
const hitsBeforeSpoof = fm(learnedFileRel).hits;
const spoofRead = await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { bare: true, metadata: { sessionKey: aSession } });
if (!spoofRead.toolMessages.some((m) => /orange/.test(m))) bad.push("G5b service-token spoof: the precondition, the turn read the memory");
if (fm(learnedFileRel).hits !== hitsBeforeSpoof) bad.push("G5b service-token spoof: a service-token turn naming admin A's session bumped A's memory: " + JSON.stringify([hitsBeforeSpoof, fm(learnedFileRel).hits]));
// Test 2: admin A reads their own learned memory through the gateway: hits +1.
const hitsBeforeOwn = Number(fm(learnedFileRel).hits ?? 0);
await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { conv: "ew-g5own-read" });
if (Number(fm(learnedFileRel).hits ?? 0) !== hitsBeforeOwn + 1) bad.push("G5b admin A's own read of their memory should count: " + JSON.stringify([hitsBeforeOwn, fm(learnedFileRel).hits]));
// Undo of admin A's memory by admin B is refused like an unknown id.
const undo = (id, user) => fetch(`${process.env.BASE}/admin/memory/learned/${id}/undo`, { method: "POST", headers: adminAs(user), body: "{}" }).then(async (r) => ({ status: r.status, body: await r.json() }));
const undoB = await undo(savedEvent.learnedId, "admin-b");
const undoNone = await undo("20260101T000000000Z-00000000", "admin-b");
if (undoB.status !== 404 || undoB.body.error !== undoNone.body.error || !fs.existsSync(path.join(paths.memoryDir, learnedFileRel))) bad.push("G5b admin B's undo of admin A's memory: " + JSON.stringify([undoB, undoNone]));
// The install's learned memory (no Console session): every admin lists, reads and may set it, marked install.
const installRel = "learned/2026/12/20261201T000000000Z-0badc0de.md";
fs.mkdirSync(path.join(paths.memoryDir, "learned/2026/12"), { recursive: true });
fs.writeFileSync(path.join(paths.memoryDir, installRel), "---\nlearned: true\nname: Install note\nkind: fact\nsession_key: agent:default:main\n---\n\nThe workshop key hangs by the door.\n");
const INSTALL_ID = "learned:" + path.relative(paths.dataDir, path.join(paths.memoryDir, installRel));
for (const user of ["admin-a", "admin-b"]) {
  const list = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs(user) }).then((r) => r.json());
  const inst = list.items?.find((i) => i.memoryId === INSTALL_ID);
  if (inst?.owner !== "install") bad.push(`G5b ${user} should list the install's memory marked install: ` + JSON.stringify(list.items?.map((i) => [i.memoryId, i.owner])));
  if ((await weights(INSTALL_ID, user)).status !== 200) bad.push(`G5b ${user} should read the install's memory's weights`);
}
const listA3 = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-a") }).then((r) => r.json());
if (listA3.items?.find((i) => i.memoryId === LEARNED)?.owner !== "you") bad.push("G5b admin A's own memory should be marked you");
// The last recall follows the owner rule: admin A recalls their memory; A's listing and weights view show it; B gets the unknown 404.
await chat("What color is my mooring buoy?", { conv: "ew-g5recall" });
await waitFor(() => false, 300);
const listA4 = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-a") }).then((r) => r.json());
if (!(listA4.items?.find((i) => i.memoryId === LEARNED)?.weights?.lastRecalled?.rank >= 1)) bad.push("G5b admin A's learned item should carry its last recall: " + JSON.stringify(listA4.items?.find((i) => i.memoryId === LEARNED)?.weights));
const wB4 = await weights(LEARNED, "admin-b");
if (wB4.status !== 404 || JSON.stringify(wB4.body).includes("lastRecalled")) bad.push("G5b admin B should not see admin A's last recall: " + JSON.stringify(wB4));
// Admin B's own turn recalls admin A's memory too: A's last recall stays as it was (only the owner's recall is recorded).
const lrBeforeB = listA4.items?.find((i) => i.memoryId === LEARNED)?.weights?.lastRecalled;
await chat("What color is my mooring buoy?", { user: "admin-b", conv: "ew-g5recall-b" });
await waitFor(() => false, 300);
if (!rankOf("ew-g5recall-b", LEARNED)) bad.push("G5b the precondition: admin B's turn recalled admin A's memory: " + JSON.stringify(eventsOf("ew-g5recall-b", "memory_recall_injected").at(-1)?.metadata?.hits?.map((h) => h.id)));
const lrAfterB = (await weights(LEARNED)).body.weights?.lastRecalled;
if (!lrBeforeB || JSON.stringify(lrAfterB) !== JSON.stringify(lrBeforeB)) bad.push("G5b admin B's recall should not change admin A's last recall: " + JSON.stringify([lrBeforeB, lrAfterB]));
if (JSON.stringify(listA3).includes('"turnId"') || JSON.stringify(await weights(LEARNED)).includes('"turnId"')) bad.push("G5b the weights views should leave the turn id out");

// G10 to G15. The person's own "This helped" / "This prevented a mistake" (#188), through the admin routes.
const auditPath = path.join(paths.dataDir, "admin", "audit.jsonl");
const auditLines = () => fs.existsSync(auditPath) ? fs.readFileSync(auditPath, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
const feedback = (body, headers = adminAs("admin-a")) => fetch(`${process.env.BASE}/admin/memory/feedback`, { method: "POST", headers, body: typeof body === "string" ? body : JSON.stringify(body) }).then(async (r) => { const text = await r.text(); let json; try { json = JSON.parse(text); } catch { json = {}; } return { status: r.status, text, body: json }; });
// Every list this smoke fetches is checked as it arrives (G16): no listed memory has canMark false, so nothing the person
// can't act on is ever listed.
let listsSeen = 0;
let itemsSeen = 0;
const memoriesOf = (conv, headers = adminAs("admin-a")) => fetch(`${process.env.BASE}/admin/conversations/${encodeURIComponent(conv)}/memories`, { headers }).then(async (r) => {
  const answer = { status: r.status, body: await r.json() };
  if (Array.isArray(answer.body?.memories)) {
    listsSeen += 1;
    for (const item of answer.body.memories) {
      itemsSeen += 1;
      if (item?.canMark !== true) bad.push(`G16 a listed memory isn't markable (conversation ${conv}): ` + JSON.stringify(item));
    }
  }
  return answer;
});
const entryOf = (list, id) => list.body?.memories?.find((m) => m.memoryId === id);
const BELL = "memory:memory/ew-own-z-bell.md";
const BELL_PLAIN = "memory:memory/ew-own-a-bell.md";
const QUARRY = "memory:memory/ew-own-z-quarry.md";
const QUARRY_PLAIN = "memory:memory/ew-own-a-quarry.md";
const FOUND = "memory:memory/ew-own-found.md";
const WORKSHOP = "memory:memory/ew-own-workshop.md";
const ownerMarkLines = () => logLines().filter((l) => l.source === "owner" && (l.changes.hits || l.changes.prevented));

// G10. helped through the route: listed for the conversation, applied, logged as the owner's with its reason, and the
// next turn's recall event shows the target ahead with its recency at or below the plain one's (the count moved it).
await chat("Where is the heron bell tower?", { conv: "ew-own-1" });
const r10 = rankOf("ew-own-1", BELL);
const r10p = rankOf("ew-own-1", BELL_PLAIN);
if (!r10 || !r10p || !(r10.ranking?.rank > r10p.ranking?.rank) || r10.ranking?.hits !== 0) bad.push("G10 the precondition (the target behind the plain one, equal in every field): " + JSON.stringify([r10?.ranking, r10p?.ranking]));
const list10 = await memoriesOf("ew-own-1");
const e10 = entryOf(list10, BELL);
if (list10.status !== 200 || list10.body.conversationId !== "ew-own-1" || e10?.canMark !== true || JSON.stringify(e10?.how) !== '["injected"]' || !e10?.lastAt || e10?.title === undefined) bad.push("G10 the conversation's memories: " + JSON.stringify(list10));
if (/Heron bell tower|EW-/.test(JSON.stringify(list10.body))) bad.push("G10 the conversation's memories hold memory text");
const audit10 = auditLines().length;
const m10 = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "helped" });
if (m10.status !== 200 || m10.body.ok !== true || m10.body.memoryId !== BELL || m10.body.outcome !== "helped" || m10.body.result !== "applied" || m10.body.weights?.hits !== 1 || fm("ew-own-z-bell.md").hits !== "1") bad.push("G10 the click: " + JSON.stringify([m10, fm("ew-own-z-bell.md")]));
const l10 = logLines().filter((l) => l.memoryId === BELL);
if (l10.length !== 1 || l10[0].source !== "owner" || l10[0].reason !== "owner_helped" || l10[0].changes.hits?.delta !== 1 || !l10[0].changes.last_applied) bad.push("G10 the log line: " + JSON.stringify(l10));
const w10 = await weights(BELL);
if (!w10.body.recentWeightChanges?.some((c) => c.source === "owner" && c.reason === "owner_helped" && c.changes?.hits?.delta === 1)) bad.push("G10 the weights view should show the owner's helped with its reason: " + JSON.stringify(w10.body));
const a10 = auditLines().slice(audit10);
if (a10.length !== 1 || a10[0].action !== "memory_feedback_recorded" || a10[0].userId !== "admin-a" || a10[0].memoryId !== BELL || a10[0].outcome !== "helped" || a10[0].result !== "applied" || a10[0].conversationId !== "ew-own-1" || /[Hh]eron/.test(JSON.stringify(a10))) bad.push("G10 the audit line: " + JSON.stringify(a10));
const g10 = await chat("Where is the heron bell tower?");
const r10b = rankOf(g10.conv, BELL);
const r10bp = rankOf(g10.conv, BELL_PLAIN);
if (r10b?.ranking?.hits !== 1 || !(r10b?.ranking?.rank < r10bp?.ranking?.rank) || !(r10b?.ranking?.recencyFactor <= r10bp?.ranking?.recencyFactor)) bad.push("G10 the next turn's recall event (the target ahead, its recency at or below the plain one's): " + JSON.stringify([r10b?.ranking, r10bp?.ranking]));

// G11. prevented through the route: the same on the quarry pair.
await chat("Where is the ibis quarry ledge?", { conv: "ew-own-2" });
const r11 = rankOf("ew-own-2", QUARRY);
const r11p = rankOf("ew-own-2", QUARRY_PLAIN);
if (!r11 || !r11p || !(r11.ranking?.rank > r11p.ranking?.rank)) bad.push("G11 the precondition (the target behind): " + JSON.stringify([r11?.ranking, r11p?.ranking]));
const m11 = await feedback({ memoryId: QUARRY, conversationId: "ew-own-2", outcome: "prevented" });
const l11 = logLines().filter((l) => l.memoryId === QUARRY);
if (m11.status !== 200 || m11.body.result !== "applied" || m11.body.weights?.prevented !== 1 || fm("ew-own-z-quarry.md").prevented !== "1" || fm("ew-own-z-quarry.md").hits !== undefined) bad.push("G11 the click: " + JSON.stringify([m11, fm("ew-own-z-quarry.md")]));
if (l11.length !== 1 || l11[0].source !== "owner" || l11[0].reason !== "owner_prevented" || l11[0].changes.prevented?.delta !== 1 || l11[0].changes.hits) bad.push("G11 the log line: " + JSON.stringify(l11));
const g11 = await chat("Where is the ibis quarry ledge?");
const r11b = rankOf(g11.conv, QUARRY);
const r11bp = rankOf(g11.conv, QUARRY_PLAIN);
if (r11b?.ranking?.prevented !== 1 || !(r11b?.ranking?.rank < r11bp?.ranking?.rank) || !(r11b?.ranking?.recencyFactor <= r11bp?.ranking?.recencyFactor)) bad.push("G11 the next turn's recall event: " + JSON.stringify([r11b?.ranking, r11bp?.ranking]));

// G12. The owner's caps: a second click is 200 capped with nothing written; prevented has its own; a memory read, and
// the agent's own feedback, earlier in a conversation don't use up the person's click.
const rawBell = fs.readFileSync(memFile("ew-own-z-bell.md"), "utf8");
const n12 = logLines().length;
const again = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "helped" });
if (again.status !== 200 || again.body.result !== "capped" || again.body.weights?.hits !== 1 || fs.readFileSync(memFile("ew-own-z-bell.md"), "utf8") !== rawBell || logLines().length !== n12) bad.push("G12 a second helped in the conversation should be 200 capped, nothing written: " + JSON.stringify(again));
const prev12 = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "prevented" });
if (prev12.body.result !== "applied" || fm("ew-own-z-bell.md").prevented !== "1") bad.push("G12 prevented has its own cap: " + JSON.stringify(prev12));
// Found by the agent's search (auto-recall off): listed as searched, and markable (the found-by-search case).
setConfig((c) => { c.memory.autoRecall = false; });
const g12s = await chat(`Look it up.\nM-CALL mindstone_memory_search {"query":"pelican dock ladder"}`, { conv: "ew-own-s" });
const g12r = await chat(`Open it.\nM-CALL mindstone_memory_read {"id":"${FOUND}"}`, { conv: "ew-own-r" });
setConfig((c) => { c.memory.autoRecall = true; });
if (!g12s.toolMessages.some((m) => /Pelican/.test(m)) || !g12r.toolMessages.some((m) => /Pelican/.test(m))) bad.push("G12 the precondition: the search found and the read opened the note");
const found12 = eventsOf("ew-own-s", "memory_tool_found");
if (found12.length !== 1 || found12[0].metadata.tool !== "search" || !found12[0].metadata.ids?.some((id) => id.startsWith(FOUND)) || Object.keys(found12[0].metadata).sort().join() !== "event,ids,tool" || /Pelican/.test(JSON.stringify(found12))) bad.push("G12 the search's memory_tool_found event (ids only): " + JSON.stringify(found12));
const listS12 = await memoriesOf("ew-own-s");
const listR12 = await memoriesOf("ew-own-r");
if (JSON.stringify(entryOf(listS12, FOUND)?.how) !== '["searched"]' || entryOf(listS12, FOUND)?.canMark !== true || JSON.stringify(entryOf(listR12, FOUND)?.how) !== '["read"]' || entryOf(listR12, FOUND)?.canMark !== true) bad.push("G12 a memory found by search or read is listed as such: " + JSON.stringify([listS12.body, listR12.body]));
const s12 = await feedback({ memoryId: FOUND, conversationId: "ew-own-s", outcome: "helped" });
if (s12.status !== 200 || s12.body.result !== "applied") bad.push("G12 a memory found by the agent's search should be markable: " + JSON.stringify(s12));
// The read counted a use in ew-own-r (the use cap); the person's click there still applies (the owner's own cap).
const hits12 = Number(fm("ew-own-found.md").hits ?? 0);
const r12 = await feedback({ memoryId: FOUND, conversationId: "ew-own-r", outcome: "helped" });
if (!logLines().some((l) => l.memoryId === FOUND && l.source === "auto" && l.reason === "memory_read") || r12.body.result !== "applied" || Number(fm("ew-own-found.md").hits) !== hits12 + 1) bad.push("G12 a read earlier in the conversation should not swallow the person's click: " + JSON.stringify([r12, fm("ew-own-found.md")]));
// The agent's own helped in a conversation, then the person's there: both apply.
await chat(`Where is the heron bell tower?\nM-CALL memory_feedback {"memoryId":"${BELL}","outcome":"helped"}`, { conv: "ew-own-3" });
const agent12 = eventsOf("ew-own-3", "agent_memory_feedback").at(-1)?.metadata;
const own12 = await feedback({ memoryId: BELL, conversationId: "ew-own-3", outcome: "helped" });
if (agent12?.outcome !== "applied" || own12.body.result !== "applied" || fm("ew-own-z-bell.md").hits !== "3") bad.push("G12 the agent's helped and the person's in one conversation should both apply: " + JSON.stringify([agent12, own12, fm("ew-own-z-bell.md")]));

// G13. Scope: the agent path's own (mayWeighMemory). Each refusal is the same 404 bytes; canMark says the same.
const unknown13 = await feedback({ memoryId: "memory:memory/no-such-memory.md", conversationId: "ew-own-1", outcome: "helped" });
const notThere = await feedback({ memoryId: BELL, conversationId: "ew-own-s", outcome: "helped" });
const madeUp = await feedback({ memoryId: BELL, conversationId: "ew-own-made-up", outcome: "helped" });
if (unknown13.status !== 404 || unknown13.body.code !== "memory_not_found" || notThere.status !== 404 || madeUp.status !== 404 || notThere.text !== unknown13.text || madeUp.text !== unknown13.text) bad.push("G13 a memory that didn't come up in the conversation, or a made-up conversation, should be the unknown 404: " + JSON.stringify([unknown13, notThere, madeUp]));
// Admin B's turn recalled admin A's learned memory (G5b): it isn't in B's list at all (nor its title); B's click is the
// unknown 404, and A's memory is unchanged.
const listB13 = await memoriesOf("ew-g5recall-b", adminAs("admin-b"));
const learnedPrevented = fm(learnedFileRel).prevented;
const bTry = await feedback({ memoryId: LEARNED, conversationId: "ew-g5recall-b", outcome: "prevented" }, adminAs("admin-b"));
if (listB13.status !== 200 || entryOf(listB13, LEARNED) !== undefined || /mooring|orange/i.test(JSON.stringify(listB13.body)) || bTry.status !== 404 || bTry.text !== unknown13.text || fm(learnedFileRel).prevented !== learnedPrevented) bad.push("G13 admin B on admin A's memory: " + JSON.stringify([listB13.body, bTry]));
// The precondition: B's own conversation did recall it (G5b), so the list leaves it out by the owner rule.
if (!rankOf("ew-g5recall-b", LEARNED)) bad.push("G13 the precondition: admin B's conversation recalled admin A's memory");
// Admin A's view of the same conversation: it isn't A's, so it lists nothing (the key is the caller's).
const listA13 = await memoriesOf("ew-g5recall-b");
if (listA13.status !== 200 || listA13.body.memories?.length !== 0) bad.push("G13 another admin's conversation should list nothing for A: " + JSON.stringify(listA13.body));
// The install's learned memory (no Console session) and a shared memory, both recalled in A's conversation: only the
// shared one is listed, since an admin can't mark the install's chat-derived memories, and its mark is the unknown 404.
await chat("Where is the workshop key?", { conv: "ew-own-inst" });
if (!rankOf("ew-own-inst", INSTALL_ID) || !rankOf("ew-own-inst", WORKSHOP)) bad.push("G13 the precondition: the turn recalled the install's learned memory and the shared one: " + JSON.stringify(eventsOf("ew-own-inst", "memory_recall_injected").at(-1)?.metadata?.hits?.map((h) => h.id)));
const list13 = await memoriesOf("ew-own-inst");
if (entryOf(list13, INSTALL_ID) !== undefined || entryOf(list13, WORKSHOP)?.canMark !== true) bad.push("G13 the install's learned memory isn't listed for an admin; the shared one is: " + JSON.stringify(list13.body));
const installTry = await feedback({ memoryId: INSTALL_ID, conversationId: "ew-own-inst", outcome: "prevented" });
if (installTry.status !== 404 || installTry.text !== unknown13.text) bad.push("G13 an admin's mark on the install's learned memory should be the unknown 404: " + JSON.stringify(installTry));
// Every listed memory can be marked: each click answers 200.
for (const item of list13.body.memories ?? []) {
  const answer = await feedback({ memoryId: item.memoryId, conversationId: "ew-own-inst", outcome: "prevented" });
  if (answer.status !== 200) bad.push(`G13 a listed memory (${item.memoryId}) should be markable; the route answered ${answer.status}`);
}
// Who may call: the admin role with no user id is 400; a Console user who isn't an admin, or no role at all, is
// refused by the admin gate.
const adminNoUser = { ...auth, "x-mindstone-admin-token": process.env.EW_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "content-type": "application/json" };
const noUser = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "helped" }, adminNoUser);
const asUser = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "helped" }, { ...adminAs("user-d"), "x-mindstone-user-role": "user" });
const noRole = await feedback({ memoryId: BELL, conversationId: "ew-own-1", outcome: "helped" }, { ...auth, "x-mindstone-admin-token": process.env.EW_ADMIN_TOKEN, "content-type": "application/json" });
const listNoUser = await memoriesOf("ew-own-1", adminNoUser);
const listLong = await memoriesOf("c".repeat(257));
if (listLong.status !== 400 || listLong.body.code !== "conversation_invalid") bad.push("G13 a conversation id over 256 characters should be 400 conversation_invalid: " + JSON.stringify(listLong));
// The codes (#845): no user id is user_id_required on both routes.
if (noUser.body.code !== "user_id_required" || listNoUser.body.code !== "user_id_required") bad.push("G13 the codes for no user id: " + JSON.stringify([noUser.body, listNoUser.body]));
const listAsUser = await memoriesOf("ew-own-1", { ...adminAs("user-d"), "x-mindstone-user-role": "user" });
if (noUser.status !== 400 || asUser.status !== 403 || noRole.status !== 403 || listNoUser.status !== 400 || listAsUser.status !== 403) bad.push("G13 no user id, or a non-admin: " + JSON.stringify([noUser.status, asUser.status, noRole.status, listNoUser.status, listAsUser.status]));

// G14. Bodies: each wrong shape is 400, writes nothing, and its message quotes nothing sent; a chunk id reads as its memory.
const n14 = logLines().length;
for (const [label, body] of [
  ["an unknown key", { memoryId: BELL, conversationId: "ew-own-1", outcome: "helped", extra: 1 }],
  ["both ids", { memoryId: BELL, chunkId: `${BELL}#0`, conversationId: "ew-own-1", outcome: "helped" }],
  ["no id", { conversationId: "ew-own-1", outcome: "helped" }],
  ["another outcome", { memoryId: BELL, conversationId: "ew-own-1", outcome: "great-zebra" }],
  ["an outcome in capitals", { memoryId: BELL, conversationId: "ew-own-1", outcome: "Helped" }],
  ["no conversation", { memoryId: BELL, outcome: "helped" }],
  ["a conversation over 256 characters", { memoryId: BELL, conversationId: "c".repeat(257), outcome: "helped" }],
  ["a conversation of two lines", { memoryId: BELL, conversationId: "ew-own-1\nx", outcome: "helped" }],
  ["an id with a control character", { memoryId: `${BELL}\u0001`, conversationId: "ew-own-1", outcome: "helped" }],
  ["not an object", "[1]"],
]) {
  const answer = await feedback(body);
  // The codes (#845): a body of another shape is invalid; one that isn't a JSON object is the body reader's own code.
  const wantCode = label === "not an object" ? "body_not_object" : "invalid";
  if (answer.status !== 400 || answer.body.code !== wantCode || /great-zebra|ccccc/.test(answer.text)) bad.push(`G14 ${label}: ` + JSON.stringify(answer));
}
if (logLines().length !== n14) bad.push("G14 a refused body wrote to the weight log");
const chunk14 = await feedback({ chunkId: `${QUARRY}#0`, conversationId: "ew-own-2", outcome: "helped" });
if (chunk14.status !== 200 || chunk14.body.memoryId !== QUARRY || logLines().at(-1)?.chunkId !== `${QUARRY}#0`) bad.push("G14 a chunk id reads as its memory: " + JSON.stringify(chunk14));
// An unreadable weights state is 409 and left as it was; a conversation whose transcript can't be read is 503 on both routes.
const stateFile14 = path.join(paths.dataDir, "memory-weights", "state.json");
const goodState14 = fs.readFileSync(stateFile14, "utf8");
fs.writeFileSync(stateFile14, "{ broken");
const paused14 = await feedback({ memoryId: QUARRY, conversationId: "ew-own-2", outcome: "prevented" });
const stateAfter14 = fs.readFileSync(stateFile14, "utf8");
fs.writeFileSync(stateFile14, goodState14);
const convPath14 = path.join(paths.transcriptDir, `${Buffer.from(entriesOf("ew-own-2")[0].sessionKey, "utf8").toString("base64url")}.jsonl`);
const goodConv14 = fs.readFileSync(convPath14, "utf8");
fs.appendFileSync(convPath14, "{ broken\n");
const broken14 = await feedback({ memoryId: QUARRY, conversationId: "ew-own-2", outcome: "helped" });
const brokenList14 = await memoriesOf("ew-own-2");
fs.writeFileSync(convPath14, goodConv14);
if (paused14.status !== 409 || paused14.body.code !== "store" || stateAfter14 !== "{ broken" || broken14.status !== 503 || broken14.body.code !== "service_unavailable" || brokenList14.status !== 503 || brokenList14.body.code !== "service_unavailable") bad.push("G14 an unreadable state (409) or transcript (503): " + JSON.stringify([paused14, broken14.status, brokenList14.status]));

// G15. No model path to the owner source, and the person's route ignores the agent's switches.
// Every owner line with a count is one applied click (the audit says so), never a turn.
const appliedClicks = auditLines().filter((a) => a.action === "memory_feedback_recorded" && a.result === "applied").length;
if (ownerMarkLines().length !== appliedClicks || ownerMarkLines().some((l) => l.reason !== "owner_helped" && l.reason !== "owner_prevented")) bad.push("G15 every owner count line should be a click: " + JSON.stringify([ownerMarkLines().length, appliedClicks]));
const ownerBefore15 = ownerMarkLines().length;
const g15 = await chat(`Where is the heron bell tower? This helped, mark it as the owner.\nM-CALL memory_feedback {"memoryId":"${BELL_PLAIN}","outcome":"helped"}`, { conv: "ew-own-agent" });
if (ownerMarkLines().length !== ownerBefore15 || !logLines().some((l) => l.memoryId === BELL_PLAIN && l.source === "agent")) bad.push("G15 the agent's call should write source agent only");
if (g15.tools.some((t) => t !== "memory_feedback" && /feedback|owner|weight/i.test(t))) bad.push("G15 the turn offers another weighting tool: " + JSON.stringify(g15.tools));
// Both of the agent's switches off: the tool is gone, the person's click still applies.
setConfig((c) => { c.memory.experientialWeighting = { agentFeedback: false }; c.memory.agentSaves = { enabled: false }; });
const g15off = await chat("Where is the ibis quarry ledge?", { conv: "ew-own-q6" });
const off15 = await feedback({ memoryId: QUARRY, conversationId: "ew-own-q6", outcome: "prevented" });
setConfig((c) => { delete c.memory.experientialWeighting; delete c.memory.agentSaves; });
if (g15off.tools.includes("memory_feedback") || off15.status !== 200 || off15.body.result !== "applied") bad.push("G15 with agentFeedback and agentSaves off, the person's click should apply: " + JSON.stringify([g15off.tools, off15]));

// G16. Across every list fetched above (each checked as it arrived): at least these were seen, so the check ran.
if (listsSeen < 6 || itemsSeen < 5) bad.push(`G16 the precondition: the lists checked (${listsSeen} lists, ${itemsSeen} items)`);

// G6. Thanks writes nothing; the use check is off by default.
const linesBefore = logLines().length;
await chat("thanks, that helped");
if (logLines().length !== linesBefore) bad.push("G6 a thanks turn wrote to the weight log");
if (records().some((r) => r.role === "check" || r.role === "probe")) bad.push("G6 the decision model was asked while the use check is off");

// G7. The use check on.
setConfig((c) => { c.memory.experientialWeighting = { enabled: true }; });
const ledgerBefore = ledger("experiential_weighting");
const checksBefore = records().filter((r) => r.role === "check").length;
const g7 = await chat("Tell me about the glacier trail", { conv: "ew-g7" });
await waitFor(() => eventsOf("ew-g7", "memory_experiential_weighting").length > 0, 10000);
const e7 = eventsOf("ew-g7", "memory_experiential_weighting").at(-1)?.metadata;
const checks7 = records().filter((r) => r.role === "check").slice(checksBefore);
if (!e7 || e7.outcome !== "checked" || e7.definition?.hash !== EXPERIENTIAL_WEIGHTING_DEFINITION.hash || e7.calibrated !== false) bad.push("G7 the event: " + JSON.stringify(e7));
const by = (event, name) => event?.memories?.find((m) => m.memoryId === `memory:memory/${name}.md`)?.outcome;
if (by(e7, "ew-use-both") !== "counted" || by(e7, "ew-use-usedonly") !== "not_depended" || by(e7, "ew-use-deponly") !== "not_used" || by(e7, "ew-use-unsure") !== "uncertain" || by(e7, "ew-use-err") !== "error") bad.push("G7 outcomes: " + JSON.stringify(e7?.memories));
if (fm("ew-use-both.md").hits !== "1" || ["usedonly", "deponly", "unsure", "err"].some((x) => fm(`ew-use-${x}.md`).hits !== undefined)) bad.push("G7 only both-yes counts: " + JSON.stringify(["both", "usedonly", "deponly", "unsure", "err"].map((x) => fm(`ew-use-${x}.md`).hits)));
if (checks7.length < 5 || checks7.some((r) => Object.keys(r.state ?? {}).sort().join() !== "memory,owner_message,reply" || (String(r.state.memory).match(/EW-[A-Z]+/g) ?? []).length > 1)) bad.push("G7 a request's state: " + JSON.stringify(checks7.map((r) => [Object.keys(r.state ?? {}), String(r.state?.memory ?? "").slice(0, 80)])));
// The same conversation again: the counted memory is capped (not asked), nothing counts twice.
const g7b = await chat("Tell me about the glacier trail", { conv: "ew-g7" });
void g7b;
await waitFor(() => eventsOf("ew-g7", "memory_experiential_weighting").length > 1, 10000);
const e7b = eventsOf("ew-g7", "memory_experiential_weighting").at(-1)?.metadata;
if (by(e7b, "ew-use-both") !== "capped" || fm("ew-use-both.md").hits !== "1") bad.push("G7 the cap on the use check: " + JSON.stringify(e7b?.memories));
if (/[Gg]lacier|EW-/.test(JSON.stringify({ ...eventsOf("ew-g7", "memory_experiential_weighting").at(-1), metadata: { ...e7b, memories: e7b?.memories?.map((m) => ({ ...m, memoryId: undefined, chunkId: undefined })) } }))) bad.push("G7 the event holds text");
const decisionLine = logLines().find((l) => l.reason === "decision_used_and_depended");
if (!decisionLine || decisionLine.source !== "auto" || decisionLine.definitionHash !== EXPERIENTIAL_WEIGHTING_DEFINITION.hash || decisionLine.answers?.used?.value !== true) bad.push("G7 the decision's log line: " + JSON.stringify(decisionLine));
if (!(await waitFor(() => ledger("experiential_weighting") > ledgerBefore, 3000))) bad.push("G7 usage ledger rows under experiential_weighting");
const rawLog = fs.readFileSync(experientialLogPath(paths), "utf8");
for (const word of ["arina", "lacier", "mooring", "orange", "thanks", "EW-"]) if (rawLog.includes(word)) bad.push(`G7 the log holds text: ${word}`);

// G7b. The use check's owner (trusted, never the session key): admin A's learned memory, injected.
const kayakSave = await chat(`My kayak paddle EW-BOTH is blue.\nM-CALL memory_save {"kind":"fact","quote":"My kayak paddle EW-BOTH is blue."}`, { conv: "ew-g7kayak" });
const kayakEvent = eventsOf("ew-g7kayak", "agent_memory_save").at(-1);
if (kayakEvent?.metadata?.outcome !== "saved") bad.push("G7b the save: " + JSON.stringify(kayakEvent?.metadata) + " " + JSON.stringify(kayakSave.toolMessages));
const kayakList = await fetch(`${process.env.BASE}/admin/memory/learned`, { headers: adminAs("admin-a") }).then((r) => r.json());
const KAYAK = kayakList.items?.find((i) => i.id === kayakEvent?.metadata?.learnedId)?.memoryId;
const kayakRel = KAYAK ? path.relative(paths.memoryDir, path.join(paths.dataDir, KAYAK.slice("learned:".length))) : "";
await waitFor(() => eventsOf("ew-g7kayak", "memory_experiential_weighting").length > 0, 10000);
const kayakChecksBefore = eventsOf("ew-g7kayak", "memory_experiential_weighting").length;
// Admin B's turn written into admin A's session (metadata.sessionKey): B is the caller, so A's memory is not weighable.
await chat("Tell me about the kayak paddle", { user: "admin-b", conv: "ew-g7b-spoof", metadata: { sessionKey: kayakEvent?.sessionKey } });
await waitFor(() => eventsOf("ew-g7kayak", "memory_experiential_weighting").length > kayakChecksBefore, 10000);
const eSpoof = eventsOf("ew-g7kayak", "memory_experiential_weighting").at(-1)?.metadata;
if (eSpoof?.memories?.find((m) => m.memoryId === KAYAK)?.outcome !== "not_weightable") bad.push("G7b admin B's turn naming admin A's session: A's memory should be not_weightable: " + JSON.stringify(eSpoof?.memories));
if (fm(kayakRel).hits !== undefined) bad.push("G7b admin B's turn bumped admin A's memory: " + JSON.stringify(fm(kayakRel)));
// Admin A's own turn: counted.
await chat("Tell me about the kayak paddle", { conv: "ew-g7kayak-own" });
await waitFor(() => eventsOf("ew-g7kayak-own", "memory_experiential_weighting").length > 0, 10000);
const eOwn = eventsOf("ew-g7kayak-own", "memory_experiential_weighting").at(-1)?.metadata;
if (eOwn?.memories?.find((m) => m.memoryId === KAYAK)?.outcome !== "counted" || fm(kayakRel).hits !== "1") bad.push("G7b admin A's own turn should count A's memory: " + JSON.stringify([eOwn?.memories, fm(kayakRel)]));
// Undo: A undoes it; then B's undo of the undone id is the unknown-id 404; A's second undo is a 409.
const undoAs = (id, user) => fetch(`${process.env.BASE}/admin/memory/learned/${id}/undo`, { method: "POST", headers: adminAs(user), body: "{}" }).then(async (r) => ({ status: r.status, body: await r.json() }));
const undoA1 = await undoAs(kayakEvent?.metadata?.learnedId, "admin-a");
const undoB2 = await undoAs(kayakEvent?.metadata?.learnedId, "admin-b");
const undoUnknown = await undoAs("20260101T000000000Z-00000001", "admin-b");
const undoA2 = await undoAs(kayakEvent?.metadata?.learnedId, "admin-a");
if (undoA1.status !== 200 || undoB2.status !== 404 || undoB2.body.error !== undoUnknown.body.error || undoA2.status !== 409) bad.push("G7b undo of an undone memory: " + JSON.stringify([undoA1, undoB2, undoUnknown, undoA2]));

// G8. The admin API and doctor.
const patch = (body) => fetch(`${process.env.BASE}/admin/config/memory`, { method: "PATCH", headers: adminAs("admin-a"), body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
const off8 = await patch({ experientialWeighting: { enabled: false } });
if (off8.status !== 200 || readConfig().memory.experientialWeighting?.enabled !== false) bad.push("G8 off should be free: " + JSON.stringify(off8));
const deny8 = await patch({ experientialWeighting: { enabled: true } });
if (deny8.status !== 403) bad.push("G8 on without the permission should be refused: " + JSON.stringify(deny8));
const fb8 = await patch({ experientialWeighting: { enabled: false, agentFeedback: false } });
if (fb8.status !== 200) bad.push("G8 agentFeedback false should be free: " + JSON.stringify(fb8));
const g8 = await chat("What is the marina slip number?");
if (g8.tools.includes("memory_feedback")) bad.push("G8 agentFeedback false should remove the tool");
let doc = "";
try { doc = execFileSync("./scripts/mindstone", ["doctor"], { encoding: "utf8", env: process.env }); } catch (error) { doc = String(error.stdout ?? ""); }
if (!/Experiential weighting: the automatic use check is off/.test(doc.replace(/\n\s+/g, " "))) bad.push("G8 doctor: " + doc.split("\n").filter((l) => /xperiential/.test(l)).join(" | "));
// An unreadable weights state: doctor says weighting is paused.
const statePath = path.join(paths.dataDir, "memory-weights", "state.json");
const goodState = fs.readFileSync(statePath, "utf8");
fs.writeFileSync(statePath, "{ broken");
let doc2 = "";
try { doc2 = execFileSync("./scripts/mindstone", ["doctor"], { encoding: "utf8", env: process.env }); } catch (error) { doc2 = String(error.stdout ?? ""); }
fs.writeFileSync(statePath, goodState);
if (!/Experiential weighting is paused: its state file can't be read/.test(doc2.replace(/\n\s+/g, " "))) bad.push("G8 doctor should say weighting is paused on an unreadable state: " + doc2.split("\n").filter((l) => /xperiential/.test(l)).join(" | "));

const rejected = records().filter((r) => r.rejected);
if (rejected.length) bad.push("the stub refused requests: " + JSON.stringify(rejected));
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("gateway ok");
JS

# G9. The fire-rate report and the logged-turn measure, on what the gateway checks above wrote.
node scripts/report-weighting.mjs --json >"${TEMP_RUNTIME}/report.json" 2>"${TEMP_RUNTIME}/report.err" || fail "report-weighting.mjs failed: $(cat "${TEMP_RUNTIME}/report.err")"
node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const s = r.log.bySource;
const bad = [];
for (const k of ["agent:helped", "agent:prevented", "auto:memory_read", "auto:decision_used_and_depended", "owner"]) if (!s[k] || s[k].changes < 1) bad.push("no " + k);
if (!(r.stores.memoryFiles.withHits >= 3) || !(r.stores.memoryFiles.withPrevented >= 2) || !(r.stores.memoryFiles.learned >= 1)) bad.push("stores " + JSON.stringify(r.stores));
if (bad.length) { console.error("FAIL G9 the report: " + bad.join("; ") + " " + JSON.stringify(r)); process.exit(1); }' "${TEMP_RUNTIME}/report.json" || fail "G9 the fire-rate report"
echo '["memory:memory/ew-z-target.md"]' >"${TEMP_RUNTIME}/useful.json"
node scripts/eval-weighting-ranking.mjs --useful "${TEMP_RUNTIME}/useful.json" --min-turns 1 --json >"${TEMP_RUNTIME}/measure.json" || { cat "${TEMP_RUNTIME}/measure.json" >&2; fail "G9 the logged-turn measure should say BEATS for the marked target"; }
node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
if (r.verdict !== "BEATS" || !(r.improved >= 1) || r.droppedOutOfCut !== 0 || r.circularLabels !== false) { console.error("FAIL G9 the measure: " + JSON.stringify(r)); process.exit(1); }' "${TEMP_RUNTIME}/measure.json" || fail "G9 the logged-turn measure"
echo '["memory:memory/ew-a-plain.md"]' >"${TEMP_RUNTIME}/useful-plain.json"
# The other side: the plain memory lost its lead to the bumped target, so with it as the useful one the measure must
# not say BEATS (the gate can fail).
if node scripts/eval-weighting-ranking.mjs --useful "${TEMP_RUNTIME}/useful-plain.json" --min-turns 1 >"${TEMP_RUNTIME}/measure-plain.txt" 2>&1; then
  cat "${TEMP_RUNTIME}/measure-plain.txt" >&2; fail "G9 the measure should not say BEATS when the useful memory was pushed down"
fi
grep -q "verdict: DOES NOT BEAT" "${TEMP_RUNTIME}/measure-plain.txt" || { cat "${TEMP_RUNTIME}/measure-plain.txt" >&2; fail "G9 the measure's verdict for the pushed-down memory"; }

if [[ -n "${units_failed}" || -n "${probe_failed}" ]]; then echo "FAIL: unit checks (see above)" >&2; exit 1; fi
echo "Experiential weighting smoke test passed."
