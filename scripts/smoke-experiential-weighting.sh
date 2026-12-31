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
#   U7b. textHolds (the core "does text A already hold text B" helper) and the echo reading: the owner's typed words
#        holding what the reply took from the memory make a both-yes an echo (no change); topic words alone, a negation
#        the memory adds (said another way in the reply) and no shared words do not; the threshold is a parameter.
#   U7c. The candidates: injected, then what the search showed or a read opened, one per memory, the fullest text the
#        agent saw; search hits left out on a digest not measured for them; at most 12 asked a turn, injected first.
#   U7d. The queue with a measured table injected through its constructor: a classification skip is recorded only on a
#        measured digest; a tag changed to an unmeasured digest (read anew each job) asks and records nothing and the
#        turn's deferred reads count as reads; a digest measured for recall only asks no search hit; with the real,
#        empty table the digest isn't asked for.
#   U7e. The classification a turn's check runs under (the line index.ts passes to the queue): the same for a check that
#        may run by default as for one on by hand; none when it can't run or classification is off.
#   U7f. At most one job per conversation waits: a newer turn supersedes the same conversation's job that hasn't
#        started (skipped_superseded, nothing asked, its deferred read counted as a read); another conversation's job
#        runs; one request in flight at a time.
#   U7f-b. The cap counts live jobs only: while one job is held, its conversation sends 20 turns (19 superseded, each
#          giving its place back at once); another conversation's turn is then checked, nothing is skipped_queue, and
#          at most 2 jobs are live in the burst.
#   U7f-c. At the cap (16 live jobs from 16 conversations, one running): a new conversation's turn is skipped_queue; a
#          newer turn of a conversation whose job is waiting still fits, supersedes it and is checked.
#   U7h. The invariant: every due turn ends in exactly one terminal event (terminal checked, skipped with skipReason, or
#        error with errorClass only), across checked, both classification skips, the queue's cap, superseded, no typed
#        words, switched off at the job's start, the digest unreadable and unmeasured, a refused model on two turns
#        (one event each) and a job that throws. No event carries an error's message.
#   U7i. The gateway closes: a held job and two waiting jobs each get exactly one skipped_shutdown, and nothing after;
#        a job closed during its digest read writes no second event; a turn queued after the close, while another job
#        waits on its decision request, gets its one skipped_shutdown at once (in enqueue).
#   U7j. The run journal and the in-flight markers (run-journal.ts): a job mid-flight has its marker (ids only); a run
#        that ends then leaves it, and the next start record carries it, read before the markers are cleared; a clean
#        close drops the marker with its skipped_shutdown, and the close record follows those events; a job dropped
#        with its store leaves none; 25 starts, 25 records (never trimmed); the host's boot time reads.
#   U7k. The built gateway writes the start record before it listens, and closes through endRun.
#   U7g. Timeouts: a decision request past its deadline is a DecisionError marked timedOut, and the check's event
#        counts timeouts apart from (and among) its errors.
#   U8c. The run decision (useCheckRunFor, pure) in each state with an injected table: off; on by hand on any digest;
#        by default only on a digest measured for recall (search hits only when measured for them), off with nothing
#        measured, an unreadable or unmeasured digest, or an entry for another Definition.
#   U8. Settings: the switch is three-state (false off, true on by hand, absent the per-digest default); true, or
#       removing an explicit false, needs the advanced permission; false and removing true are free; the default-on
#       writers are free to switch.
#   U8v. The switch fails closed, on tev1's digest with the real table: absent or exactly "default" runs by default,
#        exactly true on by hand, and every other value (false, "false", "off", 0, 1, null, "", "true", "on",
#        "Default", "default ", {}, []) is off; an unlisted value is carried for doctor's warning and the config's check
#        refuses writing one (not one already in the file). The same for every level above it:
#        memory.experientialWeighting or memory itself present but not a plain object (false, null, a string, a number,
#        an array, true) reads off with its own reason and is refused by the config's check when written.
#        The permission (the advanced-settings walk, changedPaths then isAdvancedChange, as PATCH /admin/config and the
#        agents writes run it): a write under memory compares experientialWeightingSwitch on the config before and
#        after; a change needs what an `enabled` change needs (to off free, to on unless it was on, to the default
#        when it was off). From each malformed shape (memory false, [] or null; memory.experientialWeighting false,
#        "off" or []) a write of a sibling key only (memory.autoRecall, or memory.experientialWeighting.readCounts or
#        agentFeedback) moves off to the default and isn't free; the same write with enabled false is free. A sibling
#        write that leaves the switch as it was (a well-formed level, or an enabled that isn't a boolean and stays) is
#        free. An unlisted value, or a malformed level, written over on reads off, so it is free like false. Each
#        direction: toward on (the default to on, off to on) needs the permission; toward off (enabled false, or
#        memory or memory.experientialWeighting written as false or "off", from the default or on) is free, and the
#        config's check still refuses the malformed value.
#   U8b. The digest read (/api/tags, main's shared reader): a listed digest reads, a sha256: prefix taken off and the
#        hex lowercased; a remote entry reads marked remote (U8c: the use check reads it as unreadable); a missing
#        model, an HTTP error and a malformed digest don't. The measured table matches on the digest and the live Definition, bands and echo
#        threshold, not on the tag's name.
#   U9. memory_feedback: offered only on the owner's own trusted Console turn (not a bare service-token caller's, a
#       connector's, a non-owner's, a delegated child's, an edit's, or with it switched off); an unknown memory and
#       another person's chat-derived memory are refused with the same words; a read of another person's memory is not
#       counted; the tools statement carries the when-to-use line.
#   U10. The weight log: every field change, source, ids, deltas or values, time; no text from any memory or message.
#   U11. The probe set is well formed; probe-decision.mjs --definition experiential-weighting --set passes a gold stub
#        and fails a stub that answers one false use; fails a stub that finds 6 of 13 uses (the found line) and passes
#        one that finds 7; reads an echo as an echo, not a false use; scores the search group; the sweep re-reads each
#        band; --record writes numbers only. The sets' own check (scripts/check-use-check-sets.mjs, with its self-test)
#        passes: kinds as planned, a why on every case, the calibration set apart from the probe sets, the echo
#        threshold the rule's choice. The script's header names only npm scripts that exist.
#   U20. The measured table and its evidence: every entry's Definition hash, bands and echo threshold are the live
#        ones and its two answer records per group re-read to pass the bar case for case; the depended band is the
#        rule's choice on the committed calibration records (0.8 with none), and each entry lists every one of them;
#        the live code matches tev1's entry and one altered value doesn't; MEMORY_STRATEGY.md states the bar's lines
#        and names the measured digests (or that none has passed).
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
#   G5c. With the use check off (a read counts at once): a service-token read naming admin A's session doesn't bump A's
#        memory; A's own read does.
#   G6. "thanks, that helped" with no tool call writes nothing; nothing ever asks the decision model while the use
#       check is off.
#   G7. The use check on: one request per injected memory with only its state; only both-yes counts; event and log
#       hold no text; usage ledger rows under experiential_weighting.
#   G7b. The check's owner is the trusted caller: admin B's turn written into admin A's session lists A's memory
#        not_weightable, whether recall injected it, B's memory search showed it or B's memory read opened it, and no
#        decision request carries its text; A's own turn counts it.
#   G8. The admin API: the use check on needs the advanced permission; agentFeedback false removes the tool; doctor.
#   G22. The switch's state rule over HTTP, an admin without the permission: PATCH /admin/config/memory from a
#        malformed level (memory false or null; memory.experientialWeighting false, "off" or []) with a sibling key
#        only is refused (403, file unchanged); with enabled false, or a sibling write that leaves the switch as it
#        was, it is saved. Each direction: the default or on to off (enabled false) is saved, off to on (enabled true)
#        is refused. PATCH /admin/agents/<id> with a malformed level in the file is saved (it writes nothing under
#        memory).
#   G23. The config PATCH validates, then walks: memory.experientialWeighting false or "off" over an absent section is
#        422 "invalid" with the check's words, the file unchanged (not 200, not 403); a write that both fails the check
#        and needs the permission is 422 "invalid"; the permission alone (recallCheck on) is 403 "advanced".
#   G20. The three states on the real path (the gateway's own table, nothing added): by default on an unmeasured digest
#        the check stays off (no request; one skipped_digest_unmeasured event; with nothing measured the digest isn't
#        even asked for), and so with /api/tags failing (skipped_digest_unreadable); switched off, the turn isn't due
#        (no event, no useCheckDue mark); on, forced by hand, the check runs end to end on the same unmeasured digest
#        (the event names it, byDefault false). Doctor says which, on the CLI and GET /admin/doctor.
#   G20m. Default on the real path against the gateway's own entry (tev1's digest): the decision model listing nimble's
#         digest reads it and stays off (no request, one skipped_digest_unmeasured event naming the digest, no hit
#         added); listing tev1's digest under the same tag
#         name, the check runs by default (byDefault true, the digest named) and counts (one hit in all, so nimble's
#         added none; its absence is checked after the tev1 turn's event, which can only follow its job). Doctor says which.
#   G20v. The switch's values on tev1's digest, on the real path: only true, absent and "default" run; false, every
#         unlisted value, and memory.experientialWeighting or memory that isn't an object write no event and add no
#         hit; doctor warns about enabled "false", memory.experientialWeighting false and memory false.
#   R1 to R6. The trial's count script on a fixture data dir: the counts; each use-check hit joined to its own turn's
#         shown set (NOT-SHOWN for a memory shown nowhere, on another turn, or with no reply entry; a "#" in a file's
#         name kept); EW2; seeded samples, ids only and stable; no text; the denominator with the turns replaced
#         (skipped_superseded) and dropped at the cap (skipped_queue) beside the timeouts; and search and read hits
#         joined through #879's memory_tool_found (core's event name).
#   R7 to R16. The count script's review rows: a NOT-SHOWN hit written after --to on a turn inside the window is
#         caught (R7); a cut line, a missing data dir and a missing log exit 2 with no report (R8); a turn that showed
#         a memory with no use-check event is no_event and failing (R9); without --gateway-log, "bar 4 unverified" and
#         exit 3, with it exit 0 (R10); odd ids (spaces and key-like text, a newline, NFC and NFD, U+202E) parse back
#         exactly from the JSON rows (R11); a memory_feedback event alone keeps a memory out of EW2 (R12); the samples
#         match golden lines (R13); a hit its own turn's event doesn't list as counted fails (R14); a document id
#         ending in "#<digits>" is matched whole (R15); the gateway log's five failure texts, windowed by their own
#         time when they carry one (R16); the shown sample is weightable memories on due turns, the rest counted by
#         why (not_weightable, turn_not_due) (R17). NO-EVENT turns by their unclean end, from the run journal
#         (gateway/runs.jsonl) and the operator notes, never the gateway log: an operator note between the reply and the
#         next start is excused (R18); with none, unknown and against bar 4, and a clean close with no event unknown too
#         (R19); a start whose inflightAtPriorEnd isn't empty is crash_use_check with its STOP line, before a reboot or
#         a note (R20); no start after it, unexplained and against bar 4 (R21); four in an hour, the storm's STOP line
#         (R22); skipped_shutdown is a skip (R23); a host boot after the reply is host_reboot, excused (R24); a note
#         after the next start excuses nothing, one at the start does (R25); a journal of 25 starts is read whole
#         (R26); a record or note of the wrong shape fails closed (R27); a recent due turn with no event while the
#         gateway is up is pending, out of bar 4 and the storm, exit 4, and two hours old it is unexplained (R28).
#   P1 to P5. The labeler's packet script: each row's user message, the memory as shown (an injected chunk verified by
#         its hash, a search snippet, a document as read) and the reply; a marker in each thing taken out (hits and
#         last_applied, use-check and feedback events, memory_feedback tool calls) never reaches it; an unverified chunk
#         has no text; an output folder inside the data dir, a link or one holding files is refused; a bad row writes
#         nothing. P6 to P8: a read the turn didn't do is a note, not the document; with no recall index a file memory's
#         one chunk is rebuilt and verifies against its real hash; a row that can't be shown faithfully is
#         labelable false, with the packet's unlabelable line. G24: the count script and the packet over this smoke's
#         own gateway data dir (memory.vectorStore "memory"), verified counts by way shown. G25: the gateway's own run
#         journal starts with a start record written before its first turn, each start with the host's boot time.
#   G20f. Data classification on the check's job: a Confidential turn, the decision model cleared for Internal only,
#         records skipped_classification and asks the decision model nothing.
#   G21. Search hits and reads as candidates (the check on by hand), through the memory tools' one onFound: a search
#        hit the reply uses and depends on counts (via search, asked with the snippet shown); one it doesn't use
#        doesn't; while the check runs a read is judged by it (a not-depended read doesn't count); with the check off a
#        read counts as before (G3, G3b, G5c).
#   G21f. With the check switched off, the agent's search and read still write memory_tool_found (tool and ids), and no
#         check runs.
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
  textHolds, holdTokens, readWeightingOutcome, USE_CHECK_ECHO_THRESHOLD, useCheckLive, useCheckDigestPassed,
  experientialWeightingSwitch, ollamaModelDigest, upsertIsolatedProvider, useCheckRunFor, useCheckNeedsDigest,
  MEASURED_DIGESTS, measuredDigestFor, readModelDigest, USE_CHECK_FEATURE, useCheckParameters, useCheckMeasurements,
  validateMindStoneConfig, DecisionError,
} = core;
const USE_CHECK_MEASURED = useCheckMeasurements();
const { consoleConversationSessionKey } = await import("./packages/mindstone-gateway/dist/index.js");
const { memoryFeedbackToolForTurn, countMemoryRead, useCheckCandidates, ExperientialWeightingQueue, useCheckTurnClassification } = await import("./packages/mindstone-gateway/dist/experiential-weighting.js");
const { toolsStatement } = await import("./packages/mindstone-gateway/dist/pi-tools-statement-extension.js");
const { isAdvancedChange, changedPaths } = await import("./packages/mindstone-gateway/dist/admin-api.js");
const bad = [];
// A later step that throws still reports the rows that failed before it, by name (a kill is a named row, not a crash).
process.on("exit", (code) => { if (code !== 0 && bad.length && !bad.printed) console.error(bad.map((b) => "FAIL " + b).join("\n")); });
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

// U7b. textHolds and the echo reading.
{
  // The helper itself: its own threshold (a parameter), normalization, negations, nothing considered.
  const h = (holder, text, within, threshold) => textHolds({ holder, text, ...(within !== undefined ? { within } : {}), threshold });
  if (!h("the heron dock gate code", "Heron dock gate code", undefined, 1).held) bad.push("U7b a text the holder has word for word is held");
  const half = h("heron gate", "heron gate quay pier", undefined, 0.5);
  if (!half.held || half.share !== 0.5 || half.considered !== 4 || h("heron gate", "heron gate quay pier", undefined, 0.6).held) bad.push("U7b the threshold is the caller's: " + JSON.stringify(half));
  if (!holdTokens("It doesn’t open; WON'T close").has("not") || holdTokens("doesn't").has("doesn") || !holdTokens("Larkin’s ＨＯＵＳＥ").has("house") || !holdTokens("Larkin's").has("larkin") || holdTokens("Larkin's").has("s")) bad.push("U7b normalization: " + JSON.stringify([...holdTokens("It doesn’t open; WON'T close"), ...holdTokens("Larkin’s ＨＯＵＳＥ")]));
  if (h("anything", "Quay pier", "nothing alike", 0).held || h("anything", "Quay pier", "nothing alike", 0).considered !== 0) bad.push("U7b no word considered is not held");
  // The echo reading: a certain both-yes.
  const both = { answers: { used: { type: "noul", value: true, probability: 0.95, certain: true }, depended: { type: "noul", value: true, probability: 0.95, certain: true } } };
  const read = (ownerMessage, memoryText, reply) => readWeightingOutcome(both, { ownerMessage, memoryText, reply });
  if (read("The shed code is 5521; text it to the gardener.", "The shed code is 5521.", "Hi, the shed code is 5521.") !== "echo") bad.push("U7b the owner's own words, repeated: an echo");
  if (read("What's the shed code?", "Shed code: 5521.", "The shed code is 5521.") !== "used") bad.push("U7b the owner's topic words only (the memory gives the value): a use");
  if (read("Should I accept a meeting on Friday?", "The owner doesn't accept meetings on Friday.", "Since you don't accept anything on Friday, decline it.") !== "used") bad.push("U7b a negation the memory adds: a use");
  if (read("Should I accept the Friday meeting?", "The owner doesn't accept meetings on Friday.", "Your Friday stays meeting-free, so decline; accept a Thursday slot instead.") !== "used") bad.push("U7b a negation the reply words another way: still a use");
  if (read("Thanks.", "Quay pier lamp.", "You're welcome.") !== "used") bad.push("U7b no shared words: the model's answer stands");
  if (USE_CHECK_ECHO_THRESHOLD <= 0.5 || USE_CHECK_ECHO_THRESHOLD > 1) bad.push("U7b the echo threshold");
  // Through the runner: an echo candidate's outcome is echo, and its answers are still recorded.
  const echoed = await weighInjectedMemories({
    ownerMessage: "The shed code is 5521; text it to the gardener.", reply: "Hi, the shed code is 5521.", model: "decider",
    candidates: [{ key: "e1", text: "The shed code is 5521." }],
    decide: async () => ({ ...both, answers: { ...both.answers, contradicted: { type: "noul", value: false, probability: 0.9, certain: true } }, requests: 1 }),
  });
  if (echoed[0]?.outcome !== "echo" || echoed[0]?.answers?.used?.value !== true) bad.push("U7b the runner's echo: " + JSON.stringify(echoed));
}

// U7c. The candidates and the per-turn cap.
{
  const hit = (n, text = `Note ${n}.`) => ({ id: `memory:memory/ew-cand-${n}.md`, sourceId: `memory:memory/ew-cand-${n}.md`, chunkId: `memory:memory/ew-cand-${n}.md#0`, kind: "custom", text });
  const shown = [{ via: "search", memory: hit("a", "snippet a") }, { via: "search", memory: hit("b", "snippet b") }, { via: "read", memory: hit("c", "read c") }, { via: "read", memory: hit("b", "read b whole") }, { via: "search", memory: hit("d", "snippet d") }];
  const c1 = useCheckCandidates([hit("a", "injected a")], shown, { search: true });
  if (c1.map((c) => `${c.memoryKey.slice(-7)}:${c.via}:${c.hit.text}`).join("|") !== "nd-a.md:recall:injected a|nd-b.md:read:read b whole|nd-c.md:read:read c|nd-d.md:search:snippet d") bad.push("U7c one per memory, the fullest text: " + JSON.stringify(c1.map((c) => [c.memoryKey, c.via, c.hit.text])));
  const c2 = useCheckCandidates([hit("a", "injected a")], shown, { search: false });
  if (c2.map((c) => c.via).join() !== "recall,read,read") bad.push("U7c search hits left out when not measured for them: " + JSON.stringify(c2.map((c) => [c.memoryKey, c.via])));
  // The queue, on by hand: 10 injected and 5 search hits (all different memories), one also injected: 12 asked.
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  upsertIsolatedProvider(agentDir, "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "k", models: [{ id: "decider" }] }, { replace: true });
  for (let i = 0; i < 15; i += 1) fs.writeFileSync(path.join(paths.memoryDir, `ew-cand-${i}.md`), `Candidate note ${i}.\n`);
  const asked = [];
  const events = [];
  const queue = new ExperientialWeightingQueue({ decide: async ({ state }) => { asked.push(state.memory); return { answers: { used: { type: "noul", value: false, probability: 0.95, certain: true }, depended: { type: "noul", value: false, probability: 0.95, certain: true }, contradicted: { type: "noul", value: false, probability: 0.95, certain: true } }, requests: 1 }; }, appendEvent: (e) => events.push(e), paths });
  const injected = Array.from({ length: 10 }, (_, i) => hit(i, `Candidate note ${i}.`));
  const searched = [...Array.from({ length: 5 }, (_, i) => ({ via: "search", memory: hit(10 + i, `snippet ${10 + i}`) })), { via: "search", memory: hit(0, "snippet 0") }];
  queue.enqueue({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: "agent:default:main", agentId: "default", runId: "r-cap", userEntry: { id: "u-cap", role: "user", text: "Which notes matter here?" }, assistantEntry: { id: "a-cap", role: "assistant", text: "These ones." }, callerKey: "install-owner", injected, shown: searched });
  await queue.idle();
  const e = events.at(-1)?.metadata;
  const viaOf = (n) => e?.memories?.find((m) => m.memoryId === `memory:memory/ew-cand-${n}.md`);
  if (asked.length !== 12 || e?.counts?.skippedPastMax !== 3 || viaOf(0)?.via !== "recall" || viaOf(10)?.via !== "search" || viaOf(11)?.via !== "search" || viaOf(12) || asked.filter((m) => m.includes("Candidate note 0.")).length !== 1) bad.push("U7c the cap: 12 asked, injected first, each memory once: " + JSON.stringify({ asked: asked.length, counts: e?.counts, memories: e?.memories?.map((m) => [m.memoryId, m.via]) }));
  if (e?.byDefault !== false || e?.digest !== undefined) bad.push("U7c on by hand, with no digest read: " + JSON.stringify({ byDefault: e?.byDefault, digest: e?.digest }));
}

// U7d. On by default: a classification skip is recorded only once the digest shows the check would run; on an
// unmeasured digest the turn's deferred reads count as reads, and nothing is asked or recorded.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const D = "e".repeat(64);
  const live = useCheckLive();
  // A measured table injected through the queue's constructor (unit tests only; the gateway passes none, so it reads
  // the shared MEASURED_DIGESTS, and nothing outside the code adds to that).
  const entry = (digest, groups) => ({ feature: USE_CHECK_FEATURE, tag: "stub/decider", digest, definition: { name: "experiential_weighting", version: 1, hash: live.hash }, parameters: useCheckParameters(live), commit: "u", measured: "u", groups });
  const g = { counts: { falseUses: 0, notUses: 1, found: 1, goldUses: 1 }, records: ["u", "u"] };
  const table = [entry(D, { recall: g })];
  // One queue, the digest its fetch lists changed between turns (a tag pulled): each job reads it anew.
  let listed = D;
  let tagsAsked = 0;
  const tagsFetch = async () => { tagsAsked += 1; return new Response(JSON.stringify({ models: [{ name: "decider", model: "decider", digest: listed }] }), { status: 200, headers: { "content-type": "application/json" } }); };
  const asked = [];
  const events = [];
  const q = new ExperientialWeightingQueue({ decide: async ({ state }) => { asked.push(state.memory); return { answers: { used: { type: "noul", value: false, probability: 0.95, certain: true }, depended: { type: "noul", value: false, probability: 0.95, certain: true }, contradicted: { type: "noul", value: false, probability: 0.95, certain: true } }, requests: 1 }; }, appendEvent: (ev) => events.push(ev), paths, fetchImpl: tagsFetch, measuredTable: table });
  const turn = (n, extra = {}) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } } }, paths, sessionKey: `agent:default:u7d-${n}`, agentId: "default", runId: `r-u7d-${n}`, userEntry: { id: `u-u7d-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7d-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-1.md", sourceId: "memory:memory/ew-cand-1.md", chunkId: "memory:memory/ew-cand-1.md#0", kind: "custom", text: "Candidate note 1." }], ...extra });
  q.enqueue(turn(1, { classification: { skip: "above the decision model's level" } }));
  await q.idle();
  const e1 = events.at(-1)?.metadata;
  if (asked.length || e1?.outcome !== "skipped_classification" || e1?.byDefault !== true || e1?.digest !== D.slice(0, 12)) bad.push("U7d a measured digest's classification skip: " + JSON.stringify(events.map((ev) => ev.metadata)));
  // The tag now names an unmeasured digest: its one terminal event (skipped_digest_unmeasured), nothing asked, the
  // deferred read counted as a read.
  listed = "f".repeat(64);
  const n1 = events.length;
  const hitsOf = () => readExperientialFields(resolveWeightableMemories(["memory:memory/ew-cand-2.md"], { paths }).get("memory:memory/ew-cand-2.md"), { paths }).hits ?? 0;
  const hitsBefore = hitsOf();
  q.enqueue(turn(2, { classification: { skip: "above the decision model's level" }, shown: [{ via: "read", memory: { id: "memory:memory/ew-cand-2.md", sourceId: "memory:memory/ew-cand-2.md", chunkId: "memory:memory/ew-cand-2.md", kind: "custom", text: "Candidate note 2." } }], deferredReads: ["memory:memory/ew-cand-2.md"] }));
  await q.idle();
  if (asked.length || events.length !== n1 + 1 || events.at(-1)?.metadata?.outcome !== "skipped_digest_unmeasured" || events.at(-1)?.metadata?.digest !== "ffffffffffff" || hitsOf() !== hitsBefore + 1) bad.push("U7d an unmeasured digest: skipped_digest_unmeasured, nothing asked, the deferred read counted: " + JSON.stringify({ events: events.slice(n1).map((ev) => ev.metadata), hitsBefore, hitsAfter: hitsOf() }));
  // Measured for recall only: the injected memory is asked, the search hit isn't (counted on the event).
  listed = D;
  q.enqueue(turn(3, { shown: [{ via: "search", memory: { id: "memory:memory/ew-cand-3.md", sourceId: "memory:memory/ew-cand-3.md", chunkId: "memory:memory/ew-cand-3.md#0", kind: "custom", text: "snippet 3" } }] }));
  await q.idle();
  const e3 = events.at(-1)?.metadata;
  if (asked.length !== 1 || e3?.counts?.searchNotAsked !== 1 || e3?.byDefault !== true || e3?.memories?.some((m) => m.via === "search")) bad.push("U7d a digest measured for recall only asks no search hit: " + JSON.stringify({ asked: asked.length, counts: e3?.counts }));
  // With nothing measured (an empty table), a default turn doesn't ask for the digest.
  {
    const before = tagsAsked;
    let asked0 = 0;
    const events0 = [];
    const q0 = new ExperientialWeightingQueue({ decide: async () => { asked0 += 1; throw new Error("not asked"); }, appendEvent: (ev) => events0.push(ev), paths, fetchImpl: tagsFetch, measuredTable: [] });
    q0.enqueue(turn(4));
    await q0.idle();
    if (tagsAsked !== before) bad.push(`U7d with no measured digest, /api/tags should not be asked (asked ${tagsAsked - before} times)`);
    if (asked0 || events0.length !== 1 || events0[0].metadata?.outcome !== "skipped_digest_unmeasured" || "digest" in events0[0].metadata) bad.push("U7d with no measured digest, a default turn asks nothing and records skipped_digest_unmeasured: " + JSON.stringify({ asked: asked0, events: events0.map((ev) => ev.metadata) }));
  }
}

// U7f. At most one job per conversation waits: while a slow job runs, a newer turn's job supersedes the same
// conversation's job that hasn't started (skipped_superseded: nothing asked, its deferred reads counted as reads);
// another conversation's job still runs; one job runs at a time in all.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const asked = [];
  const events = [];
  let inFlight = 0;
  let maxInFlight = 0;
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const q = new ExperientialWeightingQueue({
    decide: async ({ state }) => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      asked.push(String(state.memory));
      if (String(state.memory).includes("slow")) await gate;
      inFlight -= 1;
      return { answers: { used: no, depended: no, contradicted: no }, requests: 1 };
    },
    appendEvent: (ev) => events.push(ev),
    paths,
  });
  const READ = "memory:memory/ew-cand-13.md";
  const hitsOf = () => readExperientialFields(resolveWeightableMemories([READ], { paths }).get(READ), { paths }).hits ?? 0;
  const turn = (conv, n, text, extra = {}) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: `agent:default:u7f-${conv}`, agentId: "default", runId: `r-u7f-${n}`, userEntry: { id: `u-u7f-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7f-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-14.md", sourceId: "memory:memory/ew-cand-14.md", chunkId: "memory:memory/ew-cand-14.md#0", kind: "custom", text }], ...extra });
  const hits0 = hitsOf();
  q.enqueue(turn("x", 1, "slow note one."));
  for (let i = 0; i < 200 && asked.length < 1; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
  q.enqueue(turn("x", 2, "note two.", { shown: [{ via: "read", memory: { id: READ, sourceId: READ, chunkId: READ, kind: "custom", text: "Candidate note 13." } }], deferredReads: [READ] }));
  q.enqueue(turn("y", 3, "note three."));
  q.enqueue(turn("x", 4, "note four."));
  release();
  await q.idle();
  const outcomes = events.map((ev) => [ev.runId, ev.metadata?.outcome]);
  const of = (n) => events.find((ev) => ev.runId === `r-u7f-${n}`)?.metadata?.outcome;
  if (of(1) !== "checked" || of(2) !== "skipped_superseded" || of(3) !== "checked" || of(4) !== "checked" || asked.some((m) => m.includes("note two")) || !asked.some((m) => m.includes("note four")) || !asked.some((m) => m.includes("note three"))) bad.push("U7f a newer turn supersedes the same conversation's waiting job, not another's: " + JSON.stringify({ outcomes, asked }));
  if (hitsOf() !== hits0 + 1) bad.push(`U7f the superseded turn's deferred read counts as a read (hits ${hits0} to ${hitsOf()})`);
  if (maxInFlight !== 1) bad.push(`U7f one job at a time in all (at most ${maxInFlight} requests in flight)`);
}

// U7f-b. The cap counts live jobs only: while x's first job is held, x sends 20 turns, each replacing the one before
// (which gives its place back at once); y's turn then fits and is checked, and the live jobs never pass 2 in x's burst.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const asked = [];
  const events = [];
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const q = new ExperientialWeightingQueue({
    decide: async ({ state }) => {
      asked.push(String(state.memory));
      if (String(state.memory).includes("held")) await gate;
      return { answers: { used: no, depended: no, contradicted: no }, requests: 1 };
    },
    appendEvent: (ev) => events.push(ev),
    paths,
  });
  const turn = (conv, n, text) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: `agent:default:u7fb-${conv}`, agentId: "default", runId: `r-u7fb-${n}`, userEntry: { id: `u-u7fb-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7fb-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-12.md", sourceId: "memory:memory/ew-cand-12.md", chunkId: "memory:memory/ew-cand-12.md#0", kind: "custom", text }] });
  q.enqueue(turn("x", 0, "held note."));
  for (let i = 0; i < 200 && asked.length < 1; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
  let maxLive = q.liveJobs;
  for (let n = 1; n <= 20; n += 1) {
    q.enqueue(turn("x", n, `x note ${n}.`));
    maxLive = Math.max(maxLive, q.liveJobs);
  }
  q.enqueue(turn("y", 21, "y note."));
  release();
  await q.idle();
  const of = (n) => events.find((ev) => ev.runId === `r-u7fb-${n}`)?.metadata?.outcome;
  const tally = {};
  for (const ev of events) tally[ev.metadata?.outcome] = (tally[ev.metadata?.outcome] ?? 0) + 1;
  if (of(0) !== "checked" || of(20) !== "checked" || of(21) !== "checked" || tally.skipped_superseded !== 19 || tally.skipped_queue || maxLive > 2 || q.liveJobs !== 0) bad.push("U7f-b one conversation's burst doesn't fill the cap; another conversation's turn is checked: " + JSON.stringify({ x0: of(0), x20: of(20), y: of(21), tally, maxLive, liveAfter: q.liveJobs }));
}

// U7f-c. A newer turn of a conversation with a waiting job fits at the cap: c0's job is held (running), c1 to c15 each
// queue one job (16 live, the cap). A turn from a new conversation (c16) is dropped (skipped_queue); a newer turn of c5
// (whose job is waiting) still fits, supersedes c5's waiting job and is checked, and the live jobs stay at 16.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const asked = [];
  const events = [];
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const q = new ExperientialWeightingQueue({
    decide: async ({ state }) => {
      asked.push(String(state.memory));
      if (String(state.memory).includes("held")) await gate;
      return { answers: { used: no, depended: no, contradicted: no }, requests: 1 };
    },
    appendEvent: (ev) => events.push(ev),
    paths,
  });
  const turn = (conv, n, text) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: `agent:default:u7fc-${conv}`, agentId: "default", runId: `r-u7fc-${n}`, userEntry: { id: `u-u7fc-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7fc-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-12.md", sourceId: "memory:memory/ew-cand-12.md", chunkId: "memory:memory/ew-cand-12.md#0", kind: "custom", text }] });
  q.enqueue(turn("c0", 0, "held note."));
  for (let i = 0; i < 200 && asked.length < 1; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
  for (let c = 1; c <= 15; c += 1) q.enqueue(turn(`c${c}`, c, `c${c} note.`));
  const liveAtCap = q.liveJobs;
  q.enqueue(turn("c16", 16, "c16 note."));
  q.enqueue(turn("c5", 17, "c5 newer note."));
  const liveAfterNewer = q.liveJobs;
  release();
  await q.idle();
  const of = (n) => events.find((ev) => ev.runId === `r-u7fc-${n}`)?.metadata?.outcome;
  if (liveAtCap !== 16 || of(16) !== "skipped_queue" || of(17) !== "checked" || of(5) !== "skipped_superseded" || liveAfterNewer !== 16 || q.liveJobs !== 0) bad.push("U7f-c at the cap, a newer turn of a conversation with a waiting job fits; a new conversation's doesn't: " + JSON.stringify({ liveAtCap, c16: of(16), c5newer: of(17), c5older: of(5), liveAfterNewer, liveAfter: q.liveJobs }));
}

// U7h. The invariant: every due turn ends in exactly one terminal use-check event. One queue, a run that mixes checked,
// every skip reason it can reach here (classification by hand and by default, the queue's cap, superseded, no typed
// words, switched off at the job's start, the digest unreadable, the digest unmeasured), a refused decision model on
// two turns (one event each) and a job that throws (error, its class only). Due turns (each one enqueued) equal the
// terminal events, one per turn: none missing, none doubled.
{
  const { DecisionModelRefusedError } = await import("./packages/mindstone-gateway/dist/decision-model.js");
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const live = useCheckLive();
  const D = "d".repeat(64);
  const table = [{ feature: USE_CHECK_FEATURE, tag: "stub/decider", digest: D, definition: { name: "experiential_weighting", version: 1, hash: live.hash }, parameters: useCheckParameters(live), commit: "u", measured: "u", groups: { recall: { counts: { falseUses: 0, notUses: 1, found: 1, goldUses: 1 }, records: ["u", "u"] } } }];
  const byHand = { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } };
  const byDefault = { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } } };
  const switchedOff = { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: false } } };
  // Per job, in order: the config its start reads (or a throw), and for a default job the /api/tags answer.
  const configs = [];
  const tagAnswers = [];
  let currentTags;
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const events = [];
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const q = new ExperientialWeightingQueue({
    decide: async ({ state }) => {
      if (String(state.memory).includes("held")) await gate;
      if (String(state.memory).includes("refuse")) throw new DecisionModelRefusedError("the decision model is refused SECRET-REFUSAL-TEXT");
      return { answers: { used: no, depended: no, contradicted: no }, requests: 1 };
    },
    appendEvent: (ev) => events.push(ev),
    paths,
    // A job whose store wrapper throws after the job wrote its terminal event: no second event.
    inStore: async (p, work) => {
      const result = await work();
      if (p?.throwAfter) throw new RangeError("SECRET-AFTER-TEXT");
      return result;
    },
    // Each job's start reads its config here, and sets what /api/tags answers for that job (the reader may ask more than once).
    liveConfig: () => {
      const next = configs.shift();
      currentTags = tagAnswers.shift();
      if (next === "throw") throw new TypeError("SECRET-THROWN-TEXT");
      return next;
    },
    fetchImpl: async () => (currentTags === "down" ? new Response("{}", { status: 500 }) : new Response(JSON.stringify({ models: [{ name: "decider", model: "decider", digest: currentTags }] }), { status: 200, headers: { "content-type": "application/json" } })),
    measuredTable: table,
  });
  const due = [];
  let n = 0;
  const turn = (conv, config, text, extra = {}) => {
    n += 1;
    const t = { config, paths: extra.throwAfter ? { ...paths, throwAfter: true } : paths, sessionKey: `agent:default:u7h-${conv}`, agentId: "default", runId: `r-u7h-${n}`, userEntry: { id: `u-u7h-${n}`, role: "user", text: extra.owner ?? "Which notes matter?" }, assistantEntry: { id: `a-u7h-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-12.md", sourceId: "memory:memory/ew-cand-12.md", chunkId: "memory:memory/ew-cand-12.md#0", kind: "custom", text }], ...(extra.classification ? { classification: extra.classification } : {}) };
    due.push({ runId: t.runId, want: extra.want });
    return t;
  };
  // Batch 1: the cap. A held job (checked), 15 waiting jobs of other conversations (checked, but c5's superseded), a
  // new conversation's turn at the cap (skipped_queue), and a newer turn of c5 (checked).
  const job = (config) => {
    configs.push(config);
    tagAnswers.push(undefined);
  };
  q.enqueue(turn("c0", byHand, "held note.", { want: "checked" }));
  job(byHand);
  for (let i = 0; i < 200 && configs.length; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
  for (let c = 1; c <= 15; c += 1) {
    q.enqueue(turn(`c${c}`, byHand, `c${c} note.`, { want: c === 5 ? "skipped_superseded" : "checked" }));
    job(byHand);
  }
  q.enqueue(turn("c16", byHand, "c16 note.", { want: "skipped_queue" }));
  q.enqueue(turn("c5", byHand, "c5 newer note.", { want: "checked" }));
  job(byHand);
  release();
  await q.idle();
  // Batch 2: every other path, one job each, in this order.
  const plan = [
    ["classification by hand", byHand, "note.", { classification: { skip: "above the decision model's level" }, want: "skipped_classification", noJob: true }],
    ["no typed words", byHand, "note.", { owner: "> quoted only", want: "skipped_no_typed_text" }],
    ["switched off at the job's start", byHand, "note.", { start: switchedOff, want: "skipped_switched_off" }],
    ["the digest unreadable", byDefault, "note.", { tags: "down", want: "skipped_digest_unreadable" }],
    ["the digest unmeasured", byDefault, "note.", { tags: "e".repeat(64), want: "skipped_digest_unmeasured" }],
    ["classification by default", byDefault, "note.", { tags: D, classification: { skip: "above the decision model's level" }, want: "skipped_classification" }],
    ["refused, first turn", byHand, "refuse note.", { want: "refused" }],
    ["refused, second turn", byHand, "refuse note.", { want: "refused" }],
    ["a job that throws", byHand, "note.", { start: "throw", want: "error" }],
    ["a job that throws after its terminal event", byHand, "note.", { throwAfter: true, want: "checked" }],
    ["checked by default", byDefault, "note.", { tags: D, want: "checked" }],
  ];
  for (const [label, config, text, extra] of plan) {
    q.enqueue(turn(label.replace(/\W+/g, "-"), config, text, extra));
    if (!extra.noJob) {
      configs.push(extra.start ?? config);
      tagAnswers.push(extra.tags);
    }
  }
  await q.idle();
  const byRun = new Map();
  for (const ev of events) byRun.set(ev.runId, [...(byRun.get(ev.runId) ?? []), ev.metadata]);
  const wrong = due.filter((d) => (byRun.get(d.runId) ?? []).length !== 1 || byRun.get(d.runId)[0].outcome !== d.want);
  const kinds = events.map((ev) => ev.metadata?.terminal);
  const strays = events.filter((ev) => !due.some((d) => d.runId === ev.runId));
  const errorEvent = events.find((ev) => ev.metadata?.outcome === "error")?.metadata;
  const refusedEvents = events.filter((ev) => ev.metadata?.outcome === "refused").map((ev) => ev.metadata);
  if (wrong.length || events.length !== due.length || strays.length || kinds.some((k) => !["checked", "skipped", "error"].includes(k))) bad.push("U7h every due turn ends in exactly one terminal event: " + JSON.stringify({ due: due.length, events: events.length, wrong: wrong.map((d) => [d.runId, d.want, (byRun.get(d.runId) ?? []).map((m) => m.outcome)]) }));
  if (errorEvent?.terminal !== "error" || errorEvent.errorClass !== "TypeError" || refusedEvents.length !== 2 || refusedEvents.some((m) => m.terminal !== "error" || m.errorClass !== "DecisionModelRefusedError") || events.some((ev) => ev.metadata?.terminal === "skipped" && ev.metadata.skipReason !== ev.metadata.outcome.slice("skipped_".length))) bad.push("U7h the terminal fields: error by its class, skipped by its reason: " + JSON.stringify({ errorEvent, refusedEvents }));
  if (/SECRET/.test(JSON.stringify(events))) bad.push("U7h an event carries an error's message text: " + JSON.stringify(events.filter((ev) => /SECRET/.test(JSON.stringify(ev))).map((ev) => ev.metadata)));
  if (q.liveJobs !== 0) bad.push(`U7h the queue drains (${q.liveJobs} live)`);
}

// U7i. The gateway closes (closeForShutdown, first in close()): a held job and two waiting jobs of two other
// conversations each get exactly one skipped_shutdown; releasing the held job afterwards adds no event, and the waiting
// jobs ask nothing.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const asked = [];
  const events = [];
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const q = new ExperientialWeightingQueue({
    decide: async ({ state }) => {
      asked.push(String(state.memory));
      if (String(state.memory).includes("held")) await gate;
      return { answers: { used: no, depended: no, contradicted: no }, requests: 1 };
    },
    appendEvent: (ev) => events.push(ev),
    paths,
  });
  const turn = (conv, n, text) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: `agent:default:u7i-${conv}`, agentId: "default", runId: `r-u7i-${n}`, userEntry: { id: `u-u7i-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7i-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-12.md", sourceId: "memory:memory/ew-cand-12.md", chunkId: "memory:memory/ew-cand-12.md#0", kind: "custom", text }] });
  q.enqueue(turn("x", 0, "held note."));
  for (let i = 0; i < 200 && asked.length < 1; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
  q.enqueue(turn("y", 1, "y note."));
  q.enqueue(turn("z", 2, "z note."));
  q.closeForShutdown();
  const atClose = events.map((ev) => [ev.runId, ev.metadata?.outcome, ev.metadata?.terminal, ev.metadata?.skipReason]);
  release();
  await q.idle();
  const want = [["r-u7i-0", "skipped_shutdown", "skipped", "shutdown"], ["r-u7i-1", "skipped_shutdown", "skipped", "shutdown"], ["r-u7i-2", "skipped_shutdown", "skipped", "shutdown"]];
  const after = events.map((ev) => [ev.runId, ev.metadata?.outcome, ev.metadata?.terminal, ev.metadata?.skipReason]);
  if (JSON.stringify(atClose) !== JSON.stringify(want) || JSON.stringify(after) !== JSON.stringify(want) || asked.length !== 1 || q.liveJobs !== 0) bad.push("U7i on close each live job's turn gets one skipped_shutdown, and nothing after: " + JSON.stringify({ atClose, after, asked: asked.length, live: q.liveJobs }));
  // A job closed while it waits on its digest read: the read then answers an unmeasured digest, and the job writes no
  // second event (its turn already has skipped_shutdown).
  {
    const live = useCheckLive();
    const table = [{ feature: USE_CHECK_FEATURE, tag: "stub/decider", digest: "d".repeat(64), definition: { name: "experiential_weighting", version: 1, hash: live.hash }, parameters: useCheckParameters(live), commit: "u", measured: "u", groups: { recall: { counts: { falseUses: 0, notUses: 1, found: 1, goldUses: 1 }, records: ["u", "u"] } } }];
    let answer;
    let fetched = 0;
    const tagsGate = new Promise((resolve) => { answer = resolve; });
    const events2 = [];
    const q2 = new ExperientialWeightingQueue({
      decide: async () => { throw new Error("not asked"); },
      appendEvent: (ev) => events2.push(ev),
      paths,
      measuredTable: table,
      fetchImpl: async () => { fetched += 1; await tagsGate; return new Response(JSON.stringify({ models: [{ name: "decider", model: "decider", digest: "e".repeat(64) }] }), { status: 200, headers: { "content-type": "application/json" } }); },
    });
    q2.enqueue({ ...turn("w", 9, "default note."), config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } } } });
    for (let i = 0; i < 200 && !fetched; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
    q2.closeForShutdown();
    answer();
    await q2.idle();
    const got2 = events2.map((ev) => ev.metadata?.outcome);
    if (!fetched || JSON.stringify(got2) !== JSON.stringify(["skipped_shutdown"])) bad.push("U7i a job closed during its digest read writes no second event: " + JSON.stringify({ fetched, got2 }));
  }
  // A turn queued after the gateway closed (a request still in flight while it stops), with another job still waiting on
  // its decision request: the late turn's skipped_shutdown is written at once, in enqueue, not behind that job (the
  // process can exit before the job settles); after the job is released it still has exactly one.
  {
    let release3;
    const gate3 = new Promise((resolve) => { release3 = resolve; });
    let asked3 = 0;
    const events3 = [];
    const q3 = new ExperientialWeightingQueue({ decide: async () => { asked3 += 1; await gate3; return { answers: { used: no, depended: no, contradicted: no }, requests: 1 }; }, appendEvent: (ev) => events3.push(ev), paths });
    q3.enqueue(turn("u", 7, "held note."));
    for (let i = 0; i < 200 && asked3 < 1; i += 1) await new Promise((resolve) => setTimeout(resolve, 10));
    q3.closeForShutdown();
    q3.enqueue(turn("v", 8, "late note."));
    const lateAtOnce = events3.filter((ev) => ev.runId === "r-u7i-8").map((ev) => ev.metadata?.outcome);
    release3();
    await q3.idle();
    const lateAfter = events3.filter((ev) => ev.runId === "r-u7i-8").map((ev) => ev.metadata?.outcome);
    if (asked3 !== 1 || JSON.stringify(lateAtOnce) !== JSON.stringify(["skipped_shutdown"]) || JSON.stringify(lateAfter) !== JSON.stringify(["skipped_shutdown"])) bad.push("U7i a turn queued after the close, behind a job waiting on its request, ends in one skipped_shutdown at once: " + JSON.stringify({ asked3, lateAtOnce, lateAfter }));
  }
}

// U7j. The run journal and the use check's in-flight markers (gateway run-journal.ts; the PM's structural NO-EVENT
// ruling): a job mid-flight has its marker (ids only); a run that ends then (no close) leaves it, and the next start
// record carries it, read before the markers are cleared; a clean close writes skipped_shutdown and drops the marker at
// once, and the close record comes after those events; a job dropped with its store leaves no marker; the journal is
// appended to, never trimmed, across 25 starts; the host's boot time reads on Linux and macOS.
{
  const rj = await import("./packages/mindstone-gateway/dist/run-journal.js");
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const jdir = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-journal-"));
  const records = (dir = jdir) => fs.existsSync(rj.runJournalPath(dir)) ? fs.readFileSync(rj.runJournalPath(dir), "utf8").split("\n").filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return { unparsed: l }; } }) : [];
  const markerFiles = () => fs.existsSync(rj.inflightMarkerDir(jdir)) ? fs.readdirSync(rj.inflightMarkerDir(jdir)).map((f) => { try { return JSON.parse(fs.readFileSync(path.join(rj.inflightMarkerDir(jdir), f), "utf8")); } catch { return { unparsed: f }; } }) : [];
  const markerKeys = () => markerFiles().map((m) => m.turnKey).sort();
  const no = { type: "noul", value: false, probability: 0.95, certain: true };
  const turn = (n) => ({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: `agent:default:u7j-${n}`, agentId: "default", runId: `r-u7j-${n}`, userEntry: { id: `u-u7j-${n}`, role: "user", text: "Which notes matter?" }, assistantEntry: { id: `a-u7j-${n}`, role: "assistant", text: "These." }, callerKey: "install-owner", injected: [{ id: "memory:memory/ew-cand-12.md", sourceId: "memory:memory/ew-cand-12.md", chunkId: "memory:memory/ew-cand-12.md#0", kind: "custom", text: "held note." }] });
  const held = (events, extra = {}) => {
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    let asked = 0;
    const q = new ExperientialWeightingQueue({ decide: async () => { asked += 1; await gate; return { answers: { used: no, depended: no, contradicted: no }, requests: 1 }; }, appendEvent: (ev) => events.push(ev), paths, inflight: rj.inflightMarkers(() => jdir), ...extra });
    return { q, release: () => release(), asked: () => asked };
  };
  const waitFor = async (ok) => { for (let i = 0; i < 200 && !ok(); i += 1) await new Promise((resolve) => setTimeout(resolve, 10)); };
  // A job mid-flight when its run ends with no close (a crash or a kill): the next start record carries its marker.
  {
    const events = [];
    const h = held(events);
    h.q.enqueue(turn(0));
    await waitFor(() => h.asked() >= 1);
    const midFlight = markerFiles();
    const start = rj.recordRunStart(jdir, { now: 1000, pid: 11, hostBootAt: 500 });
    const after = markerKeys();
    const last = records().at(-1);
    if (JSON.stringify(midFlight.map((m) => Object.keys(m).sort())) !== JSON.stringify([["startedAt", "turnKey"]]) || midFlight[0]?.turnKey !== "r-u7j-0/a-u7j-0") bad.push("U7j a job mid-flight has its in-flight marker, ids only: " + JSON.stringify(midFlight));
    if (JSON.stringify(start.inflightAtPriorEnd) !== JSON.stringify(["r-u7j-0/a-u7j-0"]) || after.length !== 0 || JSON.stringify(last) !== JSON.stringify({ start: 1000, pid: 11, hostBootAt: 500, inflightAtPriorEnd: ["r-u7j-0/a-u7j-0"] })) bad.push("U7j the next start record carries the marker the run left, read before the markers are cleared: " + JSON.stringify({ start, after, last }));
    h.release();
    await h.q.idle();
  }
  // A clean close: skipped_shutdown and the marker gone at once (the job still held), then the close record.
  {
    const events = [];
    const h = held(events);
    h.q.enqueue(turn(1));
    await waitFor(() => h.asked() >= 1);
    const before = markerKeys();
    const order = [];
    const atClose = {};
    await rj.endRun(h.q, jdir, async () => { order.push("stop"); }, (dir) => {
      atClose.events = events.map((ev) => ev.metadata?.outcome);
      atClose.markers = markerKeys();
      order.push("close");
      rj.recordRunClose(dir, { now: 2000, pid: 11 });
    });
    h.release();
    await h.q.idle();
    if (JSON.stringify(before) !== JSON.stringify(["r-u7j-1/a-u7j-1"]) || JSON.stringify(atClose.markers) !== JSON.stringify([])) bad.push("U7j a clean close drops the job's marker with its skipped_shutdown: " + JSON.stringify({ before, atClose }));
    if (JSON.stringify(order) !== JSON.stringify(["stop", "close"]) || JSON.stringify(atClose.events) !== JSON.stringify(["skipped_shutdown"]) || JSON.stringify(records().at(-1)) !== JSON.stringify({ close: 2000, pid: 11 }) || events.length !== 1) bad.push("U7j the close record comes after the skipped_shutdown events: " + JSON.stringify({ order, atClose, last: records().at(-1), events: events.length }));
  }
  // A job dropped with its removed store (inStore answers undefined): no event, and its marker goes.
  {
    const events = [];
    const h = held(events, { inStore: async () => undefined });
    h.q.enqueue(turn(2));
    await h.q.idle();
    if (markerKeys().length !== 0 || events.length !== 0) bad.push("U7j a job dropped with its store leaves no in-flight marker: " + JSON.stringify({ markers: markerKeys(), events: events.length }));
  }
  // The journal is appended to, never trimmed: 25 starts, 25 records, in order.
  {
    const many = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-journal-many-"));
    for (let i = 0; i < 25; i += 1) rj.recordRunStart(many, { now: 10_000 + i, pid: 7, hostBootAt: null });
    const got = records(many).map((r) => r.start);
    if (JSON.stringify(got) !== JSON.stringify(Array.from({ length: 25 }, (_, i) => 10_000 + i))) bad.push("U7j the run journal keeps every start, past 20: " + JSON.stringify(got));
    fs.rmSync(many, { recursive: true, force: true });
  }
  // The host's boot time: a time in the past on Linux and macOS, else null.
  {
    const boot = rj.hostBootAt();
    const ok = ["linux", "darwin"].includes(process.platform) ? Number.isFinite(boot) && boot > 0 && boot <= Date.now() : boot === null;
    if (!ok) bad.push(`U7j the host's boot time reads on ${process.platform}: ${boot}`);
  }
  fs.rmSync(jdir, { recursive: true, force: true });
}

// U7k. The gateway writes the run journal's start record before it listens (before it can take a turn), and its close
// goes through endRun: read from the built gateway.
{
  const built = fs.readFileSync("./packages/mindstone-gateway/dist/index.js", "utf8");
  const startAt = built.indexOf("recordRunStart(runtimePathsFromEnv().dataDir)");
  const listenAt = built.indexOf("server.listen(port, host, () => {");
  if (startAt < 0 || listenAt < 0 || startAt > listenAt || !built.includes("await endRun(experientialWeighting, runtimePathsFromEnv().dataDir,")) bad.push("U7k the start record is written before the gateway listens, and close() ends through endRun: " + JSON.stringify({ startAt, listenAt }));
}

// U7g. Timeouts: the decision client marks a request whose deadline ran out (timedOut), and the check's event counts
// those apart (counts.timeouts) as well as among its errors.
{
  const { postSystemOne } = core;
  const hang = (_url, init) => new Promise((_resolve, reject) => { init.signal.addEventListener("abort", () => reject(new Error("aborted"))); });
  let thrown;
  try {
    await postSystemOne({ baseUrl: "http://127.0.0.1:9", body: { model: "m", state: { a: "b" }, questions: { q: { type: "noul", instructions: "Is it?", criteria: { true: "Yes.", false: "No." } } } }, deadline: Date.now() + 50, fetchImpl: hang });
  } catch (error) {
    thrown = error;
  }
  if (!(thrown instanceof DecisionError) || thrown.timedOut !== true) bad.push("U7g a request past its deadline is a DecisionError marked timedOut: " + String(thrown?.message ?? thrown));
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const events = [];
  const late = new DecisionError("backend_error", "no answer before the deadline", undefined, { timedOut: true });
  const down = new DecisionError("backend_error", "the decision model's server could not be reached");
  const q = new ExperientialWeightingQueue({ decide: async ({ state }) => { throw String(state.memory).includes("late") ? late : down; }, appendEvent: (ev) => events.push(ev), paths });
  q.enqueue({ config: { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: { enabled: true } } }, paths, sessionKey: "agent:default:u7g", agentId: "default", runId: "r-u7g", userEntry: { id: "u-u7g", role: "user", text: "Which notes matter?" }, assistantEntry: { id: "a-u7g", role: "assistant", text: "These." }, callerKey: "install-owner", injected: [11, 12].map((n) => ({ id: `memory:memory/ew-cand-${n}.md`, sourceId: `memory:memory/ew-cand-${n}.md`, chunkId: `memory:memory/ew-cand-${n}.md#0`, kind: "custom", text: n === 11 ? "late note." : "down note." })) });
  await q.idle();
  const counts = events.at(-1)?.metadata?.counts;
  if (counts?.timeouts !== 1 || counts?.errors !== 2) bad.push("U7g the event counts one timeout among two errors: " + JSON.stringify(counts));
}

// U7e. The classification a turn's check job runs under: the same for a check that may run by default as for one on
// by hand (the line index.ts passes to the queue), none when the check can't run or classification is off.
{
  const { classificationPolicyFor } = core;
  const loaded = classificationPolicyFor({ classification: { enabled: true, models: { clearance: [{ match: "*", level: "internal" }] } } });
  const ledger = (level) => ({ level, labels: [], reasons: [], added: { level, reasons: [] } });
  const classified = { loaded, ledger: ledger("confidential"), fullLedger: ledger("confidential") };
  const forSettings = (settings) => useCheckTurnClassification({ classified, settings, sessionKey: "agent:default:u7e" });
  const byDefault = forSettings({ on: true, byDefault: true, decisionModel: "stub/decider" });
  const byHand = forSettings({ on: true, decisionModel: "stub/decider" });
  if (!byDefault?.skip || !byHand?.skip) bad.push("U7e a Confidential turn's check is skipped, on by default as on by hand: " + JSON.stringify({ byDefault, byHand }));
  if (forSettings({ on: false, decisionModel: "stub/decider" }) !== undefined || useCheckTurnClassification({ settings: { on: true, byDefault: true, decisionModel: "stub/decider" }, sessionKey: "s" }) !== undefined) bad.push("U7e none when the check can't run or classification is off");
}

// U8c. The run decision (pure), each state with an injected measured table.
{
  const live = useCheckLive();
  const D = "a".repeat(64);
  const S = "9".repeat(64);
  const entry = (digest, groups, over = {}) => ({ feature: USE_CHECK_FEATURE, tag: "x", digest, definition: { name: "experiential_weighting", version: 1, hash: live.hash }, parameters: useCheckParameters(live), commit: "u", measured: "u", groups, ...over });
  const g = { counts: { falseUses: 0, notUses: 1, found: 1, goldUses: 1 }, records: ["u", "u"] };
  const table = [entry(D, { recall: g }), entry(S, { recall: g, search: g })];
  const decision = { name: "stub/decider", providerId: "stub", model: "decider", baseUrl: "http://127.0.0.1:9" };
  const off = { on: false };
  const hand = { on: true, decision };
  const def = { on: true, byDefault: true, decision };
  const read = (digest) => ({ ok: true, digest });
  const unreadable = { ok: false, reason: "down" };
  const cases = [
    ["off", useCheckRunFor(off, read(D), table), { run: false, why: "off" }],
    ["on by hand, unmeasured digest", useCheckRunFor(hand, read("b".repeat(64)), table), { run: true, byDefault: false, digest: "b".repeat(64), search: true }],
    ["on by hand, nothing measured, digest unreadable", useCheckRunFor(hand, unreadable, []), { run: true, byDefault: false, search: true }],
    ["default, nothing measured", useCheckRunFor(def, read(D), []), { run: false, why: "no_measured_digest" }],
    ["default, digest unreadable", useCheckRunFor(def, unreadable, table), { run: false, why: "digest_unreadable" }],
    ["default, digest not read", useCheckRunFor(def, undefined, table), { run: false, why: "digest_unreadable" }],
    ["default, a measured digest served remotely", useCheckRunFor(def, { ...read(S), remote: true }, table), { run: false, why: "digest_unreadable" }],
    ["on by hand, a digest served remotely (not recorded)", useCheckRunFor(hand, { ...read(S), remote: true }, table), { run: true, byDefault: false, search: true }],
    ["default, unmeasured digest", useCheckRunFor(def, read("b".repeat(64)), table), { run: false, why: "digest_not_measured" }],
    ["default, measured for recall only", useCheckRunFor(def, read(D), table), { run: true, byDefault: true, digest: D, search: false }],
    ["default, measured for both", useCheckRunFor(def, read(S), table), { run: true, byDefault: true, digest: S, search: true }],
    ["default, an entry for another Definition", useCheckRunFor(def, read(D), [entry(D, { recall: g }, { definition: { name: "experiential_weighting", version: 1, hash: "0".repeat(64) } })]), { run: false, why: "digest_not_measured" }],
  ];
  for (const [label, got, want] of cases) if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(`U8c ${label}: ` + JSON.stringify(got) + " not " + JSON.stringify(want));
  if (useCheckNeedsDigest(def, []) || !useCheckNeedsDigest(def, table) || !useCheckNeedsDigest(hand, []) || useCheckNeedsDigest(off, table)) bad.push("U8c whether the digest is read: by hand always, by default only with something measured, off never");
}

// U8. Settings.
if (experientialWeightingOn(undefined) || experientialWeightingOn({ memory: { experientialWeighting: {} } }) || experientialWeightingSettings({ routing: { backgroundDecisionModel: "x/y" } }).on) bad.push("U8 no decision model that resolves: not on");
if (experientialWeightingSwitch(undefined) !== "default" || experientialWeightingSwitch({ memory: { experientialWeighting: { enabled: false } } }) !== "off" || experientialWeightingSwitch({ memory: { experientialWeighting: { enabled: true } } }) !== "on") bad.push("U8 the three states");
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const withModel = (enabled) => ({ routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: enabled === undefined ? {} : { enabled } } });
  const d = experientialWeightingSettings(withModel(undefined));
  if (!d.on || d.byDefault !== true || !d.decision) bad.push("U8 absent with a decision model: may run, by default (a measured digest decides): " + JSON.stringify(d));
  const off = experientialWeightingSettings(withModel(false));
  if (off.on) bad.push("U8 false is off, whatever the digest");
  const hand = experientialWeightingSettings(withModel(true));
  if (!hand.on || hand.byDefault) bad.push("U8 true is on by hand: " + JSON.stringify(hand));
}
const ew = (enabled) => ({ memory: { experientialWeighting: enabled === undefined ? {} : { enabled } } });
if (!isAdvancedChange("memory.experientialWeighting.enabled", ew(true), {})) bad.push("U8 turning the use check on by hand should need the permission");
if (!isAdvancedChange("memory.experientialWeighting.enabled", ew(undefined), ew(false))) bad.push("U8 removing an explicit false (back to the default, which can be on) should need the permission");
if (isAdvancedChange("memory.experientialWeighting.enabled", ew(false), ew(true)) || isAdvancedChange("memory.experientialWeighting.enabled", ew(false), {})) bad.push("U8 off should be free");
if (isAdvancedChange("memory.experientialWeighting.enabled", ew(undefined), ew(true)) || isAdvancedChange("memory.experientialWeighting.enabled", ew(true), ew(true))) bad.push("U8 removing an explicit true, or leaving it, should be free");
// U8v. The switch fails closed: absent or exactly "default" is the per-digest default, exactly true is on by hand, and
// any other value is off, with tev1's digest read and the real table (its entry). An unlisted value is never a free
// change, the config's own check refuses writing one, and the settings carry it for doctor's warning.
{
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  const tev1 = { ok: true, digest: "7954dce22bc6c29c3b119656207681d12cb34434fed7caa086bfbc919bef0740" };
  const P = "memory.experientialWeighting.enabled";
  // [value, the switch, runs, byDefault]
  const values = [[undefined, "default", true, true], ["default", "default", true, true], [true, "on", true, false], [false, "off", false], ["false", "off", false], ["off", "off", false], ["no", "off", false], [0, "off", false], [1, "off", false], [null, "off", false], ["", "off", false], ["true", "off", false], ["on", "off", false], ["Default", "off", false], ["default ", "off", false], [{}, "off", false], [[], "off", false]];
  for (const [value, want, runs, byDefault] of values) {
    const label = value === undefined ? "absent" : JSON.stringify(value);
    const config = { routing: { backgroundDecisionModel: "stub/decider", pi: { agentDir } }, memory: { experientialWeighting: value === undefined ? {} : { enabled: value } } };
    const settings = experientialWeightingSettings(config);
    const run = useCheckRunFor(settings, tev1);
    if (experientialWeightingSwitch(config) !== want || run.run !== runs || (runs && run.byDefault !== byDefault) || (!runs && run.why !== "off")) bad.push(`U8v enabled ${label} on tev1's digest: ` + JSON.stringify({ switch: experientialWeightingSwitch(config), run }));
    const listed = value === undefined || value === true || value === false || value === "default";
    if (listed !== (settings.unlistedSwitch === undefined) || (!listed && !/isn't true, false or "default"/.test(settings.reason ?? ""))) bad.push(`U8v enabled ${label}: an unlisted value is carried for doctor, a listed one isn't: ` + JSON.stringify(settings));
    const issues = validateMindStoneConfig(config).filter((i) => i.includes(P));
    if (listed === (issues.length > 0)) bad.push(`U8v enabled ${label}: the config's check ${listed ? "refused a listed value" : "should refuse an unlisted value"}: ` + JSON.stringify(issues));
    // The permission follows the switch's state: an unlisted value reads off, so writing it is judged as writing off
    // (free, from off or the default); the config's check above refuses it.
    if (!listed && (isAdvancedChange(P, ew(value), ew(false)) || isAdvancedChange(P, ew(value), {}))) bad.push(`U8v enabled ${label}: writing an unlisted value reads off, so it is free like false`);
  }
  // "default" is the default: free from on or the default, not from off (false, or an unlisted value read as off).
  if (isAdvancedChange(P, ew("default"), ew(true)) || isAdvancedChange(P, ew("default"), {}) || isAdvancedChange(P, ew(undefined), ew("default"))) bad.push('U8v "default" from on or the default (and back) should be free');
  if (!isAdvancedChange(P, ew("default"), ew(false)) || !isAdvancedChange(P, ew(undefined), ew("false")) || !isAdvancedChange(P, ew("default"), ew(0))) bad.push('U8v "default" or removing it, from off (false or an unlisted value), should need the permission');
  // An unlisted value already in the file doesn't block an unrelated save.
  const kept = { memory: { experientialWeighting: { enabled: "false" } } };
  if (validateMindStoneConfig(kept, { before: kept }).some((i) => i.includes(P))) bad.push("U8v an unlisted value already in the file blocked an unrelated save");
  // Every level above the switch: `memory.experientialWeighting`, and `memory` itself, present but not a plain object,
  // reads off on tev1's digest, carries its own reason for doctor, is refused by the config's check unless unchanged,
  // and writing it (or leaving it for the default) isn't free. Paths as the admin API walks them (changedPaths).
  const decider = { backgroundDecisionModel: "stub/decider", pi: { agentDir } };
  const notObjects = [false, null, "off", 0, 1, "", [], ["enabled"], true];
  const parentCases = [
    ...notObjects.map((value) => ["memory.experientialWeighting", value, { routing: decider, memory: { experientialWeighting: value } }]),
    ...notObjects.map((value) => ["memory", value, { routing: decider, memory: value }]),
  ];
  const free = (next, prev) => !changedPaths(prev, next).some((p) => isAdvancedChange(p, next, prev));
  for (const [level, value, config] of parentCases) {
    const label = `${level} ${JSON.stringify(value)}`;
    const settings = experientialWeightingSettings(config);
    const run = useCheckRunFor(settings, tev1);
    if (experientialWeightingSwitch(config) !== "off" || run.run !== false || run.why !== "off") bad.push(`U8v ${label} on tev1's digest reads off: ` + JSON.stringify({ switch: experientialWeightingSwitch(config), run }));
    if (settings.unlistedSwitch === undefined || !(settings.reason ?? "").includes(`${level} is ${JSON.stringify(value)}, which isn't an object`)) bad.push(`U8v ${label}: its own reason, carried for doctor: ` + JSON.stringify(settings));
    if (!validateMindStoneConfig(config).some((i) => i === `${level} must be an object (or removed)`)) bad.push(`U8v ${label}: the config's check should refuse writing it: ` + JSON.stringify(validateMindStoneConfig(config)));
    if (validateMindStoneConfig(config, { before: config }).some((i) => i.includes("must be an object"))) bad.push(`U8v ${label}: already in the file, it shouldn't block an unrelated save`);
    // Written over on, it reads off: free, like writing false (the config's check refuses writing it).
    if (!free(config, { routing: decider, memory: { experientialWeighting: { enabled: true } } })) bad.push(`U8v ${label}: written over on, it reads off, so it is free like false`);
    for (const next of [{ routing: decider, memory: { experientialWeighting: { enabled: "default" } } }, { routing: decider, memory: { experientialWeighting: {} } }, { routing: decider }]) {
      if (free(next, config)) bad.push(`U8v leaving ${label} for the default should not be free (it was off): ` + JSON.stringify(next));
    }
  }
  // A write of sibling keys only (no `enabled` path in the walk) out of each malformed shape moves the switch from off to
  // the default: not free. With enabled false in the same write the switch stays off: free.
  const siblingCases = [
    ...[false, [], null].map((value) => [`memory ${JSON.stringify(value)}`, { routing: decider, memory: value }, { routing: decider, memory: { autoRecall: false } }, { routing: decider, memory: { autoRecall: false, experientialWeighting: { enabled: false } } }]),
    ...[false, "off", []].flatMap((value) => [
      [`memory.experientialWeighting ${JSON.stringify(value)} (readCounts)`, { routing: decider, memory: { experientialWeighting: value } }, { routing: decider, memory: { experientialWeighting: { readCounts: true } } }, { routing: decider, memory: { experientialWeighting: { readCounts: true, enabled: false } } }],
      [`memory.experientialWeighting ${JSON.stringify(value)} (agentFeedback)`, { routing: decider, memory: { experientialWeighting: value } }, { routing: decider, memory: { experientialWeighting: { agentFeedback: false } } }, { routing: decider, memory: { experientialWeighting: { agentFeedback: false, enabled: false } } }],
    ]),
  ];
  for (const [label, before, sibling, siblingOff] of siblingCases) {
    const walked = changedPaths(before, sibling);
    if (walked.some((p) => p.endsWith(".enabled")) || walked.length === 0) bad.push(`U8v ${label}: the sibling write's paths should name no enabled key: ` + JSON.stringify(walked));
    if (experientialWeightingSwitch(before) !== "off" || experientialWeightingSwitch(sibling) !== "default") bad.push(`U8v ${label}: the sibling write moves the switch from off to the default`);
    if (free(sibling, before)) bad.push(`U8v ${label}: a write of a sibling key only moves off to the default, so it isn't free: ` + JSON.stringify(walked));
    if (!free(siblingOff, before)) bad.push(`U8v ${label}: the same write with enabled false keeps the switch off, so it is free`);
  }
  // Each direction through the walk. Toward on needs the permission: off to the default (the sibling rows above), the
  // default to on, and off to on. Toward off is free, a malformed value into off included (the config's check still
  // refuses writing that value when it isn't already in the file).
  for (const [label, before, after] of [["the default to on", { routing: decider }, { routing: decider, memory: { experientialWeighting: { enabled: true } } }], ["off to on", { routing: decider, memory: { experientialWeighting: { enabled: false } } }, { routing: decider, memory: { experientialWeighting: { enabled: true } } }]]) {
    if (free(after, before)) bad.push(`U8v ${label} needs the permission`);
  }
  const towardOff = [
    ["the default to off (enabled false, beside a sibling)", { routing: decider, memory: { experientialWeighting: { readCounts: true } } }, { routing: decider, memory: { experientialWeighting: { readCounts: true, enabled: false } } }, false],
    ["on to off (enabled false)", { routing: decider, memory: { experientialWeighting: { enabled: true } } }, { routing: decider, memory: { experientialWeighting: { enabled: false } } }, false],
    ["the default to off (memory false)", { routing: decider }, { routing: decider, memory: false }, true],
    ["the default to off (memory.experientialWeighting false)", { routing: decider, memory: { autoRecall: true } }, { routing: decider, memory: { autoRecall: true, experientialWeighting: false } }, true],
    ['the default to off (memory.experientialWeighting "off" over {})', { routing: decider, memory: { experientialWeighting: {} } }, { routing: decider, memory: { experientialWeighting: "off" } }, true],
    ["on to off (memory.experientialWeighting false)", { routing: decider, memory: { experientialWeighting: { enabled: true } } }, { routing: decider, memory: { experientialWeighting: false } }, true],
  ];
  for (const [label, before, after, malformed] of towardOff) {
    if (experientialWeightingSwitch(after) !== "off" || experientialWeightingSwitch(before) === "off") bad.push(`U8v ${label}: the case should move the switch to off`);
    if (!free(after, before)) bad.push(`U8v ${label}: toward off is free: ` + JSON.stringify(changedPaths(before, after).filter((p) => isAdvancedChange(p, after, before))));
    if (malformed && !validateMindStoneConfig(after, { before }).some((i) => i.includes("must be an object"))) bad.push(`U8v ${label}: the config's check still refuses writing the malformed value`);
  }
  // A sibling write that leaves the switch as it was is free: a well-formed level (off, the default, on by hand), and an
  // enabled that isn't a boolean, which stays and reads off before and after.
  const unchangedCases = [
    ["enabled false", { routing: decider, memory: { autoRecall: true, experientialWeighting: { enabled: false } } }, { routing: decider, memory: { autoRecall: false, experientialWeighting: { enabled: false } } }],
    ["the default", { routing: decider, memory: { autoRecall: true, experientialWeighting: {} } }, { routing: decider, memory: { autoRecall: false, experientialWeighting: { readCounts: true } } }],
    ["on by hand", { routing: decider, memory: { experientialWeighting: { enabled: true } } }, { routing: decider, memory: { experientialWeighting: { enabled: true, readCounts: false } } }],
    ['enabled "off" (not a boolean)', { routing: decider, memory: { autoRecall: true, experientialWeighting: { enabled: "off" } } }, { routing: decider, memory: { autoRecall: false, experientialWeighting: { enabled: "off" } } }],
  ];
  for (const [label, before, after] of unchangedCases) {
    if (experientialWeightingSwitch(before) !== experientialWeightingSwitch(after)) bad.push(`U8v ${label}: the case should leave the switch as it was`);
    if (!free(after, before)) bad.push(`U8v ${label}: a sibling write that leaves the switch as it was is free: ` + JSON.stringify(changedPaths(before, after).filter((p) => isAdvancedChange(p, after, before))));
  }
}

// U8b. The digest read and the measured table.
{
  const D1 = "a".repeat(64);
  const tags = (body, status = 200) => async () => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
  const read = (fetchImpl, model = "decider") => ollamaModelDigest({ baseUrl: "http://127.0.0.1:9", model, fetchImpl });
  const ok = await read(tags({ models: [{ name: "decider:latest", model: "decider:latest", digest: D1 }] }));
  if (!ok.ok || ok.digest !== D1) bad.push("U8b a listed digest reads (decider is decider:latest): " + JSON.stringify(ok));
  for (const [label, f] of [["a missing model", tags({ models: [{ name: "other", digest: D1 }] })], ["an HTTP error", tags({}, 500)], ["a malformed digest", tags({ models: [{ name: "decider", digest: "not-a-digest" }] })], ["no listing", tags({})], ["a refused connection", async () => { throw new Error("ECONNREFUSED"); }]]) {
    const r = await read(f);
    if (r.ok || !r.reason) bad.push(`U8b ${label} should not read: ` + JSON.stringify(r));
  }
  // The shared reader takes an optional sha256: prefix and lowercases; a remote entry reads, marked remote, and the use
  // check refuses it itself (useCheckRunFor reads it as unreadable).
  const prefixed = await read(tags({ models: [{ name: "decider", digest: "sha256:" + D1.toUpperCase() }] }));
  if (!prefixed.ok || prefixed.digest !== D1) bad.push("U8b a sha256: prefixed digest reads, lowercased: " + JSON.stringify(prefixed));
  const remote = await read(tags({ models: [{ name: "decider", digest: D1, remote_host: "https://ollama.com" }] }));
  if (!remote.ok || remote.remote !== true) bad.push("U8b a remote entry reads, marked remote: " + JSON.stringify(remote));
  // The shared reader (decision/measured-digests.ts) reads the same as ollamaModelDigest.
  const shared = await readModelDigest({ baseUrl: "http://127.0.0.1:9", model: "decider" }, { fetchImpl: tags({ models: [{ name: "decider", digest: D1 }] }) });
  if (!shared.ok || shared.digest !== D1) bad.push("U8b the shared digest reader: " + JSON.stringify(shared));
  // The shared table's entries: a feature, named parameters, free-form groups with counts (no use-check names in the shape).
  const live = useCheckLive();
  const params = useCheckParameters(live);
  const entry = (over = {}) => ({ feature: USE_CHECK_FEATURE, tag: "decider:latest", digest: D1, definition: { name: "experiential_weighting", version: EXPERIENTIAL_WEIGHTING_DEFINITION.version, hash: live.hash }, parameters: { ...params }, commit: "c", measured: "2027-01-01", groups: { recall: { counts: { falseUses: 0, notUses: 29, found: 7, goldUses: 13 }, records: ["a", "b"] } }, ...over });
  if (!useCheckDigestPassed(D1, "recall", live, [entry()])) bad.push("U8b a measured digest passes");
  if (useCheckDigestPassed(D1, "search", live, [entry()])) bad.push("U8b a digest measured for recall only does not pass for search hits");
  if (useCheckDigestPassed("b".repeat(64), "recall", live, [entry()])) bad.push("U8b another digest does not pass");
  if (useCheckDigestPassed(D1, "recall", live, [entry({ definition: { name: "experiential_weighting", version: 1, hash: "0".repeat(64) } })])) bad.push("U8b an entry for another Definition hash does not pass");
  if (useCheckDigestPassed(D1, "recall", live, [entry({ parameters: { ...params, depended: params.depended - 0.05 } })]) || useCheckDigestPassed(D1, "recall", live, [entry({ parameters: { ...params, echoThreshold: params.echoThreshold - 0.1 } })])) bad.push("U8b an entry for other bands or another echo threshold does not pass");
  if (useCheckDigestPassed("decider:latest", "recall", live, [entry()]) || useCheckDigestPassed(undefined, "recall", live, [entry()])) bad.push("U8b a tag name or nothing is not a digest");
  // Another feature's entry for the same digest (implicit learning, say) is not the use check's, and the reverse.
  const other = entry({ feature: "memory_decision" });
  if (useCheckDigestPassed(D1, "recall", live, [other]) || useCheckMeasurements([other]).length !== 0) bad.push("U8b another feature's entry does not pass for the use check");
  if (!measuredDigestFor(D1, "recall", { feature: "memory_decision", hash: live.hash, parameters: params }, [other])) bad.push("U8b the shared matcher finds another feature's own entry");
  if (MEASURED_DIGESTS.some((e) => typeof e.feature !== "string" || !e.parameters || Object.values(e.groups ?? {}).some((g) => !g.counts || g.records?.length !== 2))) bad.push("U8b a shared table entry without a feature, parameters, or counts and two records per group");
}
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
  // U11e. The probe script's header names only npm scripts that exist.
  const header = fs.readFileSync("scripts/probe-decision.mjs", "utf8").split("\n").filter((l) => l.startsWith("//")).join("\n");
  const scripts = JSON.parse(fs.readFileSync("package.json", "utf8")).scripts;
  const named = [...header.matchAll(/npm run ([\w:.-]+)/g)].map((m) => m[1]);
  if (!named.length || named.some((s) => !(s in scripts))) bad.push("U11e probe-decision.mjs's header names npm scripts that don't exist: " + JSON.stringify(named.filter((s) => !(s in scripts))));
}

// U20. The measured table and its evidence; the band rule; the docs.
{
  const { scoreWeightingAnswers, weightingPassBar, chooseDependedBand, WEIGHTING_BAR_LABELS, DEPENDED_BAND_DEFAULT } = await import("./scripts/probe-score.mjs");
  const { quotableOwnerText } = core;
  const { AGENT_SAVE_STAND_INS } = await import("./packages/mindstone-gateway/dist/agent-saves.js");
  const { createHash } = await import("node:crypto");
  const live = useCheckLive();
  const textsOf = (c) => { const q = quotableOwnerText(c.owner, { standIns: AGENT_SAVE_STAND_INS }); const owner = q.ok ? q.text.replace(/\n{3,}/g, "\n\n").trim() : ""; return owner ? { ownerMessage: owner, memoryText: c.memory.text, reply: c.reply } : undefined; };
  const readRecord = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
  const setOf = (record) => { const raw = fs.readFileSync(record.set.path, "utf8"); return { set: JSON.parse(raw), sha: createHash("sha256").update(raw).digest("hex") }; };
  const score = (record, band = live.bands.depended) => { const { set } = setOf(record); return scoreWeightingAnswers(set, record.answers, { usedBand: live.bands.used, dependedBand: band, echoThreshold: live.echoThreshold, readOutcome: readWeightingOutcome, textsOf }); };
  // Every "passed" claim re-read from its two records with the code as it runs now.
  for (const e of USE_CHECK_MEASURED) {
    if (e.definition?.hash !== live.hash || JSON.stringify(e.parameters) !== JSON.stringify(useCheckParameters(live))) bad.push(`U20 ${e.tag} ${e.digest.slice(0, 12)}: the entry is for another Definition, band or echo threshold than the code's`);
    for (const [group, g] of Object.entries(e.groups ?? {})) {
      const runs = g.records.map(readRecord);
      if (runs.length !== 2) bad.push(`U20 ${e.tag} ${group}: two records`);
      const scored = runs.map((r) => {
        const { sha } = setOf(r);
        if (r.digest !== e.digest || r.definition?.hash !== live.hash || r.set.sha256 !== sha) bad.push(`U20 ${e.tag} ${group}: a record for another digest, Definition or set (${r.set.path})`);
        return score(r);
      });
      for (const [i, s] of scored.entries()) {
        const t = s.groups[group];
        if (!t || weightingPassBar(t).some((b) => !b.ok)) bad.push(`U20 ${e.tag} ${group} run ${i + 1} doesn't pass the bar re-read: ` + JSON.stringify(t));
        if (i === 0 && t && (t.falseUses !== g.counts?.falseUses || t.found !== g.counts?.found || t.goldUses !== g.counts?.goldUses || t.notUses !== g.counts?.notUses)) bad.push(`U20 ${e.tag} ${group}: the table's counts aren't the record's: ` + JSON.stringify([g, t]));
      }
      if (scored.length === 2 && JSON.stringify(scored[0].readings) !== JSON.stringify(scored[1].readings)) bad.push(`U20 ${e.tag} ${group}: the two runs differ case for case`);
    }
  }
  // The depended band is the rule's choice on the committed calibration records (the default with none).
  const recDir = "scripts/measurements/experiential-weighting";
  const calRecords = fs.existsSync(recDir) ? fs.readdirSync(recDir).filter((f) => f.endsWith(".json")).map((f) => readRecord(path.join(recDir, f))).filter((r) => r.set?.path === "scripts/calibration-sets/experiential-weighting.json" && r.definition?.hash === live.hash) : [];
  const byDigest = new Map();
  for (const r of calRecords) byDigest.set(r.digest, [...(byDigest.get(r.digest) ?? []), r]);
  const chosen = chooseDependedBand([...byDigest].map(([digest, rs]) => ({ digest, runs: rs.map((r) => (band) => Object.values(score(r, band).groups).reduce((n, t) => n + t.falseUses, 0)) })));
  if (chosen.band !== live.bands.depended) bad.push(`U20 the depended band ${live.bands.depended} is not the rule's choice ${chosen.band} on the ${calRecords.length} committed calibration records`);
  if (!calRecords.length && live.bands.depended !== DEPENDED_BAND_DEFAULT) bad.push("U20 with no calibration record the band stays the default");
  // The live code matches tev1's entry in the shared table, for both groups, through the shared matcher; one value
  // changed (each parameter by name, the Definition hash, the feature, the digest by one hex) matches nothing.
  {
    const TEV1 = "7954dce22bc6c29c3b119656207681d12cb34434fed7caa086bfbc919bef0740";
    const params = useCheckParameters(live);
    const liveMatch = { feature: USE_CHECK_FEATURE, hash: live.hash, parameters: params };
    const entry = MEASURED_DIGESTS.find((e) => e.feature === USE_CHECK_FEATURE && e.digest === TEV1);
    if (!entry || measuredDigestFor(TEV1, "recall", liveMatch) !== entry || measuredDigestFor(TEV1, "search", liveMatch) !== entry || useCheckDigestPassed(TEV1, "recall", live) !== entry) bad.push("U20 the live code should match tev1's entry for both groups: " + JSON.stringify({ params, hash: live.hash, entry: entry && { parameters: entry.parameters, hash: entry.definition.hash } }));
    if (JSON.stringify(Object.keys(params).sort()) !== JSON.stringify(Object.keys(entry?.parameters ?? {}).sort())) bad.push("U20 the entry's parameter names are the live code's: " + JSON.stringify([Object.keys(params), Object.keys(entry?.parameters ?? {})]));
    const altered = [
      ...Object.keys(params).map((name) => [`${name} + 0.05`, { ...liveMatch, parameters: { ...params, [name]: params[name] + 0.05 } }, TEV1]),
      ["another Definition hash", { ...liveMatch, hash: `${live.hash.slice(0, -1)}${live.hash.endsWith("0") ? "1" : "0"}` }, TEV1],
      ["another feature", { ...liveMatch, feature: "implicit_learning" }, TEV1],
      ["the digest's last hex changed", liveMatch, `${TEV1.slice(0, -1)}1`],
    ];
    for (const [label, alteredLive, digest] of altered) if (measuredDigestFor(digest, "recall", alteredLive)) bad.push(`U20 ${label} should match no entry`);
  }
  // Each entry names the calibration records its band was chosen on: every committed one (the rule's choice is over all
  // of them, every digest's), each a file here.
  const calFiles = fs.existsSync(recDir) ? fs.readdirSync(recDir).filter((f) => f.endsWith(".json")).map((f) => path.join(recDir, f)).filter((p) => { const r = readRecord(p); return r.set?.path === "scripts/calibration-sets/experiential-weighting.json" && r.definition?.hash === live.hash; }).sort() : [];
  for (const e of USE_CHECK_MEASURED) {
    const listed = [...(e.calibration ?? [])].sort();
    if (!calFiles.length || JSON.stringify(listed) !== JSON.stringify(calFiles)) bad.push(`U20 ${e.tag}: the entry's calibration records aren't the committed ones: ` + JSON.stringify({ listed, committed: calFiles }));
  }
  // The rule itself can choose: a digest safe from 0.65 (and at 0.60) is a candidate at 0.65; one with a false use everywhere isn't.
  const rule = chooseDependedBand([{ digest: "x", runs: [(b) => (b >= 0.6 ? 0 : 1)] }, { digest: "y", runs: [() => 1] }]);
  if (rule.band !== 0.65 || rule.candidates.length !== 1) bad.push("U20 the band rule: " + JSON.stringify(rule));
  if (chooseDependedBand([{ digest: "x", runs: [(b) => (b >= 0.7 ? 0 : 1)] }, { digest: "z", runs: [(b) => (b >= 0.75 ? 0 : 1)] }]).band !== 0.8) bad.push("U20 the band is the highest candidate's");
  // The docs: MEMORY_STRATEGY.md states the bar's lines and names the measured digests, or that none has passed.
  const strategy = fs.readFileSync("docs/refactor/MEMORY_STRATEGY.md", "utf8");
  const section = strategy.slice(strategy.indexOf("## Experiential weighting"), strategy.indexOf("## Working note"));
  for (const label of Object.values(WEIGHTING_BAR_LABELS)) if (!section.includes(label)) bad.push(`U20 MEMORY_STRATEGY.md's use-check bar is missing the line "${label}"`);
  if (!USE_CHECK_MEASURED.length && !section.includes("No decision model's digest has passed the use check's measurement yet")) bad.push("U20 MEMORY_STRATEGY.md should say no digest has passed yet");
  for (const e of USE_CHECK_MEASURED) if (!section.includes(e.digest.slice(0, 12))) bad.push(`U20 MEMORY_STRATEGY.md doesn't name the measured digest ${e.digest.slice(0, 12)}`);
  for (const doc of ["README.md", "docs/operations/LOCAL_MODELS.md"]) {
    const text = fs.readFileSync(doc, "utf8");
    for (const tag of ["tev1", "nimble"]) {
      const claims = new RegExp(`use check[^.]*\\b${tag}\\b[^.]*passed|passed[^.]*\\b${tag}\\b[^.]*use check`, "i").test(text);
      if (claims && !USE_CHECK_MEASURED.some((e) => e.tag.startsWith(tag))) bad.push(`U20 ${doc} says ${tag} passed the use check's measurement, and the table has no ${tag} entry`);
    }
  }
  // The reverse: with a digest in the table, no sentence about the use check says none has passed or calls it opt-in.
  if (USE_CHECK_MEASURED.length) {
    for (const doc of ["README.md", "docs/refactor/MEMORY_STRATEGY.md", "docs/operations/LOCAL_MODELS.md"]) {
      const stale = fs.readFileSync(doc, "utf8").split(/(?<=\.)\s+/).filter((s) => /use check/i.test(s) && /none has yet|no digest has passed|no decision model's digest has passed|\bopt-in\b/i.test(s));
      if (stale.length) bad.push(`U20 ${doc} still says the use check is opt-in or that no digest has passed: ` + stale.map((s) => s.slice(0, 160)).join(" | "));
    }
  }
}

// R1 to R16. The trial's count script (scripts/report-use-check-trial.mjs) on a fixture data dir: counts, the shown-set
// join to the hit's own turn (NOT-SHOWN hits, one shown on another turn), the EW2 rule (a memory read or memory_feedback
// on the turn excludes a memory), the seeded samples (the same seed prints the same ids), no text in the output, the
// denominator (skipped_superseded and skipped_queue beside the timeouts), and the review's rows (R7 to R16, header).
{
  const { spawnSync: spawnScript } = await import("node:child_process");
  const dataDir = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-trial-"));
  fs.mkdirSync(path.join(dataDir, "logs"));
  fs.mkdirSync(path.join(dataDir, "transcripts"));
  const at = (h, s = 0) => new Date(Date.UTC(2026, 11, 1, h, 0, s)).toISOString();
  const lines = (file, rows) => fs.writeFileSync(path.join(dataDir, file), rows.map((r) => JSON.stringify(r)).join("\n") + "\n");
  const Q = "SECRET-QUERY-TEXT";
  lines("logs/recall-usage.jsonl", [
    { ts: at(10), path: "auto", query: Q, source_type: "custom", source_path: "memory/m1.md", chunk_id: "memory:memory/m1.md#0", rank: 1, injected: true },
    { ts: at(10), path: "auto", query: Q, source_type: "custom", source_path: "memory/m2.md", chunk_id: "memory:memory/m2.md#0", rank: 2, injected: true },
    { ts: at(10), path: "auto", query: Q, source_type: "custom", source_path: "memory/m3.md", chunk_id: "memory:memory/m3.md#0", rank: 3, injected: false },
    { ts: at(11), path: "auto", query: Q, source_type: "custom", source_path: "memory/m4.md", chunk_id: "memory:memory/m4.md#0", rank: 1, injected: true },
    { ts: at(11), path: "auto", query: Q, source_type: "custom", source_path: "memory/m5.md", chunk_id: "memory:memory/m5.md#0", rank: 2, injected: false },
    { ts: at(12), path: "auto", query: Q, source_type: "custom", source_path: "memory/m3.md", chunk_id: "memory:memory/m3.md#0", rank: 1, injected: false },
    { ts: at(12), path: "manual", query: Q, source_type: "custom", source_path: "memory/m1.md", chunk_id: "memory:memory/m1.md#0", rank: 1, injected: false },
    { ts: "2026-11-30T10:00:00.000Z", path: "auto", query: Q, source_type: "custom", source_path: "memory/m8.md", chunk_id: "memory:memory/m8.md#0", rank: 1, injected: true },
    // Exactly at --to: outside the window ([from, to)).
    { ts: "2026-12-02T00:00:00.000Z", path: "auto", query: Q, source_type: "custom", source_path: "memory/m3.md", chunk_id: "memory:memory/m3.md#0", rank: 1, injected: true },
  ]);
  const m = (n) => `memory:memory/m${n}.md`;
  // A memory file whose own name holds a "#": only the chunk's "#<ordinal>" is cut when its search hit is matched.
  const NOTE = "memory:memory/notes#2.md";
  const ev = (runId, ts, metadata) => ({ id: `e-${runId}-${metadata.event}-${ts}`, sessionKey: "agent:default:t1", agentId: "default", role: "event", text: "SECRET-EVENT-TEXT", timestamp: ts, runId, metadata });
  const counted = (...ids) => ids.map(([memoryId, via, outcome = "counted"]) => ({ memoryId, chunkId: `${memoryId}#0`, via, outcome }));
  // A turn before the window (r0): its hit is in bar 1's join (every hit in the log), not in the window's counts.
  lines("transcripts/t0.jsonl", [
    { id: "u0", sessionKey: "agent:default:t0", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: "2026-11-30T10:00:00.000Z" },
    { id: "e0", sessionKey: "agent:default:t0", agentId: "default", role: "event", text: "x", timestamp: "2026-11-30T10:00:00.000Z", runId: "r0", metadata: { event: "memory_recall_injected", hits: [{ id: m(8), chunkId: `${m(8)}#0` }] } },
    { id: "a0", sessionKey: "agent:default:t0", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: "2026-11-30T10:00:01.000Z", runId: "r0", metadata: { useCheckDue: true } },
    { id: "e0b", sessionKey: "agent:default:t0", agentId: "default", role: "event", text: "x", timestamp: "2026-11-30T10:00:02.000Z", runId: "r0", metadata: { event: "memory_experiential_weighting", outcome: "checked", turnId: "a0", requests: 1, durationMs: 9, counts: { errors: 0 }, memories: counted([m(8), "recall"]) } },
  ]);
  lines("transcripts/t1.jsonl", [
    { id: "u1", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(10) },
    ev("r1", at(10), { event: "memory_recall_injected", query: Q, hits: [{ id: m(1), chunkId: `${m(1)}#0`, sha256: "sha-m1" }, { id: m(2), chunkId: `${m(2)}#0` }, { id: m(12), chunkId: `${m(12)}#0` }] }),
    ev("r1", at(10, 1), { event: core.MEMORY_TOOL_FOUND_EVENT, tool: "search", ids: [`${m(6)}#0`, `${NOTE}#0`] }),
    { id: "a1", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(10, 1), runId: "r1", metadata: { useCheckDue: true } },
    // R12. A prevented the cap stopped: no weight line, only the agent_memory_feedback event names m1.
    ev("r1", at(10, 2), { event: "agent_memory_feedback", outcome: "capped", feedback: "prevented", memoryId: m(1) }),
    ev("r1", at(10, 3), { event: "memory_experiential_weighting", outcome: "checked", turnId: "a1", requests: 3, durationMs: 1500, counts: { errors: 1, timeouts: 1 }, memories: counted([m(1), "recall"], [m(2), "recall"], [m(12), "recall", "not_used"], [m(6), "search"], [NOTE, "search"]) }),
    { id: "u2", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(11) },
    // doc#1: a configured local document whose own id ends in "#<digits>" (its chunk doc#1#0).
    ev("r2", at(11), { event: "memory_recall_injected", query: Q, hits: [{ id: m(4), chunkId: `${m(4)}#0` }, { id: "doc#1", chunkId: "doc#1#0" }] }),
    ev("r2", at(11, 1), { event: core.MEMORY_TOOL_FOUND_EVENT, tool: "read", ids: [m(7)] }),
    { id: "a2", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(11, 1), runId: "r2", metadata: { useCheckDue: true } },
    ev("r2", at(11, 2), { event: "memory_experiential_weighting", outcome: "checked", turnId: "a2", requests: 2, durationMs: 800, counts: { errors: 0 }, memories: counted([m(4), "recall"], [m(7), "read"]) }),
    { id: "u3", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(12) },
    { id: "a3", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(12, 1), runId: "r3" },
    // Two turns the check was due on and didn't run: one dropped at the queue's cap, one replaced by a newer turn.
    { id: "u4", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(12, 10) },
    { id: "a4", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(12, 11), runId: "r4", metadata: { useCheckDue: true } },
    ev("r4", at(12, 12), { event: "memory_experiential_weighting", outcome: "skipped_queue", turnId: "a4" }),
    { id: "u5", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(12, 20) },
    { id: "a5", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(12, 21), runId: "r5", metadata: { useCheckDue: true } },
    ev("r5", at(12, 22), { event: "memory_experiential_weighting", outcome: "skipped_superseded", turnId: "a5" }),
    // R9. A turn that showed a memory and has no use-check event at all.
    { id: "u6", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(12, 29) },
    ev("r6", at(12, 29), { event: "memory_recall_injected", query: Q, hits: [{ id: m(5), chunkId: `${m(5)}#0` }] }),
    { id: "a6", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(12, 30), runId: "r6", metadata: { useCheckDue: true } },
    // R17. A turn not due a check (say a non-owner's) that showed m3: left out of the shown sample (turn_not_due).
    { id: "u7", sessionKey: "agent:default:t1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(12, 40) },
    ev("r7", at(12, 40), { event: "memory_recall_injected", query: Q, hits: [{ id: m(3), chunkId: `${m(3)}#0` }] }),
    { id: "a7", sessionKey: "agent:default:t1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(12, 41), runId: "r7" },
  ]);
  // The memory files the shown sample resolves (weightable); doc#1 is no configured document, so it isn't.
  fs.mkdirSync(path.join(dataDir, "memory"));
  for (const id of [m(1), m(2), m(3), m(4), m(5), m(6), m(7), m(12), NOTE]) fs.writeFileSync(path.join(dataDir, "memory", id.slice("memory:memory/".length)), "---\nname: x\n---\n\nSECRET-MEMORY-TEXT\n");
  const hit = (memoryId, turnId, extra = {}) => ({ ts: at(13), memoryId, source: "auto", reason: "decision_used_and_depended", turnId, changes: { hits: { delta: 1, total: 1 } }, ...extra });
  lines("logs/memory-weights.jsonl", [
    hit(m(1), "a1"),
    hit(m(6), "a1", { chunkId: `${m(6)}#0` }),
    hit(m(2), "a1"),
    { ts: at(13), memoryId: m(2), source: "auto", reason: "memory_read", turnId: "u1", changes: { hits: { delta: 1, total: 2 } } },
    hit(m(4), "a2"),
    { ts: at(13), memoryId: m(4), source: "agent", turnId: "u2", changes: { hits: { delta: 1, total: 2 } } },
    hit(m(7), "a2"),
    hit(m(9), "a2"),
    hit(m(10), "a-missing"),
    // A hit on m4 naming turn a1: m4 was shown on a2, not on a1.
    hit(m(4), "a1"),
    hit(NOTE, "a1"),
    { ts: at(13), memoryId: m(1), source: "owner", changes: { critical: { value: true } } },
    hit(m(1), "a1", { ts: "2026-11-30T10:00:00.000Z" }),
    // R7: a hit on m11 (shown nowhere) written 20 s after --to, on a1 (inside the window).
    hit(m(11), "a1", { ts: "2026-12-02T00:00:20.000Z" }),
    // R14: m12 was shown on a1 and its event says not_used, yet a hit names it.
    hit(m(12), "a1"),
    // R15: only doc#1 was shown on a2.
    hit("doc", "a2"),
    // r0's own hit, before the window.
    hit(m(8), "a0", { ts: "2026-11-30T10:00:05.000Z" }),
  ]);
  const gwLog = path.join(dataDir, "gateway.log");
  fs.writeFileSync(gwLog, "[mindstone] gateway listening\n");
  const run = (args) => spawnScript(process.execPath, ["scripts/report-use-check-trial.mjs", ...args], { encoding: "utf8" });
  const report = (seed = "7", size = "3", log = gwLog) => run(["--data", dataDir, "--from", "2026-12-01T00:00:00Z", "--to", "2026-12-02T00:00:00Z", "--sample", size, "--seed", seed, "--gateway-log", log]);
  const res = report();
  const out = res.stdout;
  const has = (line) => out.split("\n").includes(line);
  // A row that doesn't parse is kept as { unparsed } so the row's own check fails by name, not by a crash.
  const rowsOf = (text, prefix) => text.split("\n").filter((l) => l.startsWith(prefix)).map((l) => { try { return JSON.parse(l.slice(l.indexOf("{"))); } catch { return { unparsed: l }; } });
  // R1. Counts (turns by their reply's time); the fixture has failing hits, so the exit is 1.
  if (res.status !== 1) bad.push(`R1 the trial report with failing counts exits 1 (got ${res.status}): ` + res.stderr);
  for (const line of ["turns: auto-recall 3; with an injected memory 2; replies in the transcripts 7", "injected: lines 3; distinct memories 3", "shown by the memory tools: search 2; read 1", "hits: agent/- 1", "hits: auto/decision_used_and_depended 13", "hits: auto/memory_read 1", "health: events 4 (checked 2, skipped_queue 1, skipped_superseded 1); requests answered 5; errors 1; timeouts 1", "health: max checks pending per conversation 1 (from reply to the check's event)", "health: per check, ms p50 800 p95 1500; per answered request (a check's time over its requests), ms p50 400 p95 500; reply to event, ms p50 1000 p95 2000", "note: ids can carry the owner's words or identifiers (memory:memory/<name>.md, a transcript chunk's session key): treat them as the owner's text"]) if (!has(line)) bad.push(`R1 the trial report should print "${line}": ` + out);
  // R2. The join, to the hit's own turn only: a memory no turn showed (m9), a reply no transcript holds (m10), a memory
  // shown on another turn of the conversation (m4, shown on a2, hit naming a1) are NOT-SHOWN; a file named with a "#"
  // matches its own searched chunk. Every hit in the log is joined (bar 1), the old hit on a0 (before the window) too.
  const notShownRows = rowsOf(out, "NOT-SHOWN ").map((r) => `${r.memoryId}|${r.turnId}`).sort();
  const wantNotShown = [`${m(9)}|a2`, `${m(10)}|a-missing`, `${m(4)}|a1`, `${m(11)}|a1`, "doc|a2"].sort();
  if (!has("use-check hits: in the window 13; in the log (bar 1) 14; joined to a shown set 9; NOT-SHOWN 5; shown but not counted on their turn's event 1") || JSON.stringify(notShownRows) !== JSON.stringify(wantNotShown) || rowsOf(out, "NOT-SHOWN ").find((r) => r.memoryId === m(10))?.note !== "no reply entry with that id") bad.push("R2 the trial report joins each use-check hit to its own turn's shown set: " + JSON.stringify(notShownRows) + " " + out);
  // R3. EW2: m6 and notes#2 (searched) and m12 (injected) count; m1 (a memory_feedback event on the turn, R12), m2 (read
  // on the turn), m4 (memory_feedback on a2), m7 (opened by the read) don't; m8's turn is outside the window.
  if (!has("EW2: 3 distinct memories")) bad.push("R3 the trial report's EW2 leaves out a memory read or given feedback on the turn: " + out);
  // R5. The denominator: the turns the check was due on, with the ones replaced and the ones dropped at the cap.
  if (!has("coverage: turns due 5: checked 2; skipped 2 (queue 1, superseded 1); error 0; replaced by a newer turn (skipped_superseded) 1; dropped at the queue cap (skipped_queue) 1; requests timed out 1; no_event 1 (due, no terminal event); doubled 0; events on turns not marked due 0")) bad.push("R5 the trial report counts the turns replaced and dropped at the cap beside the timeouts: " + out);
  // R6. Search and read hits join through #879's memory_tool_found (core's event name, and its shape: tool and ids on
  // the turn's run): m6 and notes#2 (a search's chunk ids) and m7 (a read's document id) each join their turn's shown
  // set, so none of them is NOT-SHOWN.
  if (core.MEMORY_TOOL_FOUND_EVENT !== "memory_tool_found" || [m(6), m(7), NOTE].some((id) => notShownRows.some((r) => r.startsWith(`${id}|`))) || !has("shown by the memory tools: search 2; read 1")) bad.push("R6 the trial report joins search and read hits through memory_tool_found: " + out);
  // R7. A NOT-SHOWN hit written 20 s after --to, on a turn inside the window (a1), is caught.
  if (!notShownRows.includes(`${m(11)}|a1`)) bad.push("R7 a NOT-SHOWN hit after --to on a turn in the window is caught: " + out);
  // R9. A turn that showed a memory (r6, injected m5) with no use-check event: no_event, a failing count.
  if (JSON.stringify(rowsOf(out, "NO-EVENT ")) !== JSON.stringify([{ runId: "r6", turnId: "a6", uncleanEnd: null, class: "unexplained" }])) bad.push("R9 a turn that showed a memory with no use-check event is NO-EVENT: " + out);
  // R14. A shown hit its own turn's event doesn't list as counted (m12: the event says not_used) fails.
  if (JSON.stringify(rowsOf(out, "NOT-COUNTED-ON-EVENT ")) !== JSON.stringify([{ memoryId: m(12), turnId: "a1", runId: "r1" }])) bad.push("R14 a hit its turn's event doesn't count is NOT-COUNTED-ON-EVENT: " + out);
  // R15. Only doc#1 (its chunk doc#1#0) shown on a2; a hit on "doc" is NOT-SHOWN (a document id is matched whole).
  if (!notShownRows.includes("doc|a2")) bad.push("R15 a document id ending in #<digits> is matched whole: " + out);
  // R4. The samples: one JSON object per row, ids only, the same seed prints the same lines, and no text anywhere.
  const samples = (text) => text.split("\n").filter((l) => l.startsWith("sample-"));
  const sampleKeys = ["sample", "memoryId", "turnId", "runId", "via", "chunkIds", "recallSha256", "searchPositions"];
  const parsedSamples = samples(out).map((l) => { try { return JSON.parse(l.slice(l.indexOf("{"))); } catch { return undefined; } });
  if (samples(out).length !== 6 || JSON.stringify(samples(out)) !== JSON.stringify(samples(report().stdout)) || parsedSamples.some((s) => !s || JSON.stringify(Object.keys(s)) !== JSON.stringify(sampleKeys)) || samples(out).some((l) => /[^\x20-\x7e]/.test(l))) bad.push("R4 the trial report's seeded samples: 3 hits and 3 shown pairs, one ASCII JSON object each, the same for the same seed: " + JSON.stringify(samples(out)));
  // The search hit's row carries where the search showed it, and an injected one its recall hash.
  const sm6 = rowsOf(out, "sample-").find((s) => s.memoryId === m(6));
  const all = report("7", "50");
  const allRows = rowsOf(all.stdout, "sample-hit ");
  const r6row = allRows.find((s) => s.memoryId === m(6));
  const r1row = allRows.find((s) => s.memoryId === m(1));
  if (JSON.stringify(r6row?.searchPositions) !== JSON.stringify([{ search: 1, position: 1 }]) || JSON.stringify(r6row?.via) !== JSON.stringify(["search"]) || JSON.stringify(r1row?.recallSha256) !== JSON.stringify(["sha-m1"]) || JSON.stringify(r1row?.via) !== JSON.stringify(["recall"])) bad.push("R4 a sample row carries via, chunk ids, the recall hash and the search position: " + JSON.stringify([sm6, r6row, r1row]));
  if (/SECRET/.test(out + report("8").stdout + res.stderr)) bad.push("R4 the trial report printed text");
  // R17. The shown sample: weightable memories on due turns only; doc#1 (not weightable) and m3 (shown on a turn not
  // due) are left out, and counted by why.
  const shownAll = rowsOf(all.stdout, "sample-shown ").map((s) => s.memoryId);
  if (!all.stdout.split("\n").includes("shown sample population: 8 weightable memories shown on due turns (left out: not_weightable 1, turn_not_due 1)") || shownAll.length !== 8 || shownAll.includes("doc#1") || shownAll.includes(m(3))) bad.push("R17 the shown sample is weightable memories on due turns: " + JSON.stringify(shownAll) + " " + all.stdout.split("\n").find((l) => l.startsWith("shown sample population")));
  // R10. A clean install (one turn, its hit counted on its event): exit 0 with --gateway-log, and without it "bar 4
  // unverified" and exit 3.
  const clean = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-trial-clean-"));
  fs.mkdirSync(path.join(clean, "logs"));
  fs.mkdirSync(path.join(clean, "transcripts"));
  const put = (dir, file, rows) => fs.writeFileSync(path.join(dir, file), rows.map((r) => JSON.stringify(r)).join("\n") + "\n");
  const cleanRun = (ids, opts = {}) => {
    fs.rmSync(path.join(clean, "memory"), { recursive: true, force: true });
    fs.mkdirSync(path.join(clean, "memory"));
    for (const id of ids) fs.writeFileSync(path.join(clean, "memory", id.slice("memory:memory/".length)), "---\nname: x\n---\n\nSECRET-MEMORY-TEXT\n");
    put(clean, "logs/recall-usage.jsonl", [{ ts: at(10), path: "auto", query: Q, source_type: "custom", source_path: "memory/x.md", chunk_id: `${ids[0]}#0`, rank: 1, injected: true }]);
    put(clean, "transcripts/c1.jsonl", [
      { id: "u1", sessionKey: "agent:default:c1", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: at(10) },
      { id: "e1", sessionKey: "agent:default:c1", agentId: "default", role: "event", text: "x", timestamp: at(10), runId: "r1", metadata: { event: "memory_recall_injected", hits: ids.map((id) => ({ id, chunkId: `${id}#0`, sha256: "h" })) } },
      { id: "a1", sessionKey: "agent:default:c1", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: at(10, 1), runId: "r1", metadata: { useCheckDue: true } },
      { id: "e2", sessionKey: "agent:default:c1", agentId: "default", role: "event", text: "x", timestamp: at(10, 2), runId: "r1", metadata: { event: "memory_experiential_weighting", outcome: "checked", terminal: "checked", turnId: "a1", requests: ids.length, durationMs: 10, counts: { errors: 0, timeouts: 0 }, memories: ids.map((id) => ({ memoryId: id, chunkId: `${id}#0`, via: "recall", outcome: "counted" })) } },
      ...(opts.doubled ? [{ id: "e3", sessionKey: "agent:default:c1", agentId: "default", role: "event", text: "x", timestamp: at(10, 3), runId: "r1", metadata: { event: "memory_experiential_weighting", outcome: "skipped_queue", terminal: "skipped", skipReason: "queue", turnId: "a1" } }] : []),
    ]);
    put(clean, "logs/memory-weights.jsonl", ids.map((id) => ({ ts: at(10, 3), memoryId: id, source: "auto", reason: "decision_used_and_depended", turnId: "a1", chunkId: `${id}#0`, changes: { hits: { delta: 1, total: 1 } } })));
    return run(["--data", clean, "--from", "2026-12-01T00:00:00Z", "--to", "2026-12-02T00:00:00Z", ...(opts.args ?? [])]);
  };
  // R9b. A due turn with two terminal events is DOUBLED, a failing count (exit 1).
  const twice = cleanRun([m(1)], { args: ["--gateway-log", gwLog], doubled: true });
  if (twice.status !== 1 || JSON.stringify(rowsOf(twice.stdout, "DOUBLED ")) !== JSON.stringify([{ runId: "r1", turnId: "a1", events: 2 }])) bad.push("R9 a due turn with two terminal events is DOUBLED: " + JSON.stringify([twice.status, twice.stdout]));
  const withLog = cleanRun([m(1)], { args: ["--gateway-log", gwLog] });
  const withoutLog = cleanRun([m(1)]);
  if (withLog.status !== 0 || withLog.stdout.includes("bar 4 unverified") || withoutLog.status !== 3 || !withoutLog.stdout.includes("health: bar 4 unverified: no --gateway-log")) bad.push("R10 without --gateway-log the report says bar 4 is unverified and exits 3; with it, 0: " + JSON.stringify([withLog.status, withoutLog.status, withoutLog.stdout.slice(-300)]));
  // R11. Odd ids, each injected and hit on one turn: every sample row parses back to exactly the ids, by code unit.
  const odd = ["memory:memory/plan turn=a9 run=r9.md", "memory:memory/forged.md turn=a1 run=r1\nsample-hit 9 memory=x.md", `memory:memory/caf${String.fromCharCode(0xe9)}.md`, `memory:memory/cafe${String.fromCharCode(0x301)}.md`, `memory:memory/${String.fromCharCode(0x202e)}evil.md`];
  const oddOut = cleanRun(odd, { args: ["--gateway-log", gwLog, "--sample", "10"] });
  const oddHits = rowsOf(oddOut.stdout, "sample-hit ").map((r) => r.memoryId).sort();
  const oddShown = rowsOf(oddOut.stdout, "sample-shown ").map((r) => r.memoryId).sort();
  if (oddOut.status !== 0 || JSON.stringify(oddHits) !== JSON.stringify([...odd].sort()) || JSON.stringify(oddShown) !== JSON.stringify([...odd].sort()) || samples(oddOut.stdout).length !== 10 || /[^\x20-\x7e\n]/.test(oddOut.stdout)) bad.push("R11 odd ids parse back exactly from the JSON rows: " + JSON.stringify([oddOut.status, oddHits, oddShown]));
  // R13. The samples are pinned: ids B, a, e-acute (U+00E9), z, A, _x, m10, m9, all injected and hit on a1, --seed 5 --sample 4.
  const golden = ["B", "a", String.fromCharCode(0xe9), "z", "A", "_x", "m10", "m9"].map((x) => `memory:memory/${x}.md`);
  const gold = cleanRun(golden, { args: ["--gateway-log", gwLog, "--seed", "5", "--sample", "4"] });
  const want = ["sample-hit 1 m10", "sample-hit 2 _x", "sample-hit 3 z", "sample-hit 4 A", `sample-shown 1 ${String.fromCharCode(0xe9)}`, "sample-shown 2 m9", "sample-shown 3 z", "sample-shown 4 _x"];
  const got = samples(gold.stdout).map((l) => { let id; try { id = JSON.parse(l.slice(l.indexOf("{"))).memoryId; } catch { id = `unparsed ${l}`; } return `${l.split(" ").slice(0, 2).join(" ")} ${String(id).replace("memory:memory/", "").replace(/\.md$/, "")}`; });
  if (JSON.stringify(got) !== JSON.stringify(want)) bad.push("R13 the samples match the golden lines: " + JSON.stringify(got));
  // R8. Fail closed: a cut weight line, a missing data dir and a missing gateway log each exit 2 with no report.
  fs.appendFileSync(path.join(clean, "logs/memory-weights.jsonl"), JSON.stringify({ ts: at(10, 4), memoryId: m(1), source: "auto" }).slice(0, 30));
  const cut = run(["--data", clean, "--from", "2026-12-01T00:00:00Z", "--to", "2026-12-02T00:00:00Z", "--gateway-log", gwLog]);
  const noData = run(["--data", path.join(clean, "nope"), "--from", "2026-12-01T00:00:00Z", "--to", "2026-12-02T00:00:00Z", "--gateway-log", gwLog]);
  const noLog = report("7", "3", path.join(dataDir, "missing.log"));
  const noZone = run(["--data", dataDir, "--from", "2026-12-01T00:00:00", "--to", "2026-12-02T00:00:00Z", "--gateway-log", gwLog]);
  if (cut.status !== 2 || cut.stdout !== "" || !/unreadable: .*memory-weights\.jsonl line \d+/.test(cut.stderr) || noData.status !== 2 || noData.stdout !== "" || !/not found: /.test(noData.stderr) || noLog.status !== 2 || noLog.stdout !== "" || !/not found: .*missing\.log/.test(noLog.stderr) || noZone.status !== 2) bad.push("R8 unreadable input fails closed (exit 2, named, no report): " + JSON.stringify([cut.status, cut.stderr, noData.status, noData.stderr, noLog.status, noLog.stderr, noZone.status]));
  // R16. The gateway log: the five failure texts in the window count; one before the window doesn't; one with no time
  // is counted from the whole file, and the line says so.
  const gw2 = path.join(dataDir, "gateway2.log");
  const tIn = "2026-12-01T12:00:00.000Z";
  fs.writeFileSync(gw2, [
    `${tIn} [mindstone] the automatic use check failed: x`,
    `${tIn} [mindstone] a use the decision model found could not be recorded: x`,
    `${tIn} [mindstone] the use check could not be recorded: x`,
    `${tIn} [mindstone] recording what a memory search found failed: x`,
    `${tIn} [mindstone] a memory read was not counted as a use: x`,
    "2026-11-30T12:00:00.000Z [mindstone] the automatic use check failed: before",
    "[mindstone] recording what a memory read found failed: no time",
    `${tIn} [mindstone] gateway listening`,
  ].join("\n") + "\n");
  const g16 = report("7", "3", gw2);
  if (!g16.stdout.split("\n").includes("health: gateway log failure lines 6 (5 in the window by their own time; 1 with no time, counted from the whole file)")) bad.push("R16 the gateway log's failure lines, windowed by their own time: " + g16.stdout);
  // R18 to R27. NO-EVENT turns and their unclean ends (the PM's structural ruling): due turns with no event, the
  // gateway's run journal (gateway/runs.jsonl: start and close records) and the operator notes (gateway/
  // operator-notes.jsonl, or --operator-notes). The gateway log holds a crash's stack naming the use check in every
  // case, to show the log's text decides nothing.
  {
    const ne = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-trial-ne-"));
    const t = (h, mi, s = 0) => Date.UTC(2026, 11, 1, h, mi, s);
    const iso = (ms) => new Date(ms).toISOString();
    const STACK_UC = ["TypeError: SECRET-CRASH-TEXT", "    at weigh (file:///x/packages/mindstone-gateway/dist/experiential-weighting.js:10:5)", "", "Node.js v24.22.3"];
    const start = (ms, extra = {}) => ({ start: ms, pid: 7, hostBootAt: t(8, 0), inflightAtPriorEnd: [], ...extra });
    const close = (ms) => ({ close: ms, pid: 7 });
    const note = (ms, action = "stop") => ({ at: iso(ms), by: "ops", action });
    const neRun = ({ turns, events = {}, journal, notes, notesArg, window = ["2026-12-01T00:00:00Z", "2026-12-02T00:00:00Z"] }) => {
      fs.rmSync(ne, { recursive: true, force: true });
      for (const d of ["logs", "transcripts", "gateway"]) fs.mkdirSync(path.join(ne, d), { recursive: true });
      fs.writeFileSync(path.join(ne, "logs", "recall-usage.jsonl"), "");
      fs.writeFileSync(path.join(ne, "logs", "memory-weights.jsonl"), "");
      const rowsNe = [];
      turns.forEach((ms, k) => {
        rowsNe.push({ id: `u${k}`, sessionKey: "agent:default:ne", agentId: "default", role: "user", text: "SECRET-CHAT-TEXT", timestamp: iso(ms) });
        rowsNe.push({ id: `e${k}`, sessionKey: "agent:default:ne", agentId: "default", role: "event", text: "x", timestamp: iso(ms), runId: `r${k}`, metadata: { event: "memory_recall_injected", hits: [{ id: m(1), chunkId: `${m(1)}#0` }] } });
        rowsNe.push({ id: `a${k}`, sessionKey: "agent:default:ne", agentId: "default", role: "assistant", text: "SECRET-REPLY-TEXT", timestamp: iso(ms + 1000), runId: `r${k}`, metadata: { useCheckDue: true } });
        if (events[k]) rowsNe.push({ id: `c${k}`, sessionKey: "agent:default:ne", agentId: "default", role: "event", text: "x", timestamp: iso(ms + 2000), runId: `r${k}`, metadata: { event: "memory_experiential_weighting", turnId: `a${k}`, ...events[k] } });
      });
      fs.writeFileSync(path.join(ne, "transcripts", "ne.jsonl"), rowsNe.map((r) => JSON.stringify(r)).join("\n") + "\n");
      const jsonLines = (rows) => rows.map((r) => (typeof r === "string" ? r : JSON.stringify(r))).join("\n") + "\n";
      if (journal) fs.writeFileSync(path.join(ne, "gateway", "runs.jsonl"), jsonLines(journal));
      const logFile = path.join(ne, "gateway.log");
      fs.writeFileSync(logFile, STACK_UC.join("\n") + "\n");
      const args = ["--data", ne, "--from", window[0], "--to", window[1], "--gateway-log", logFile];
      if (notes) fs.writeFileSync(path.join(ne, "gateway", "operator-notes.jsonl"), jsonLines(notes));
      if (notesArg) {
        if (notesArg.notes) fs.writeFileSync(path.join(ne, "notes-elsewhere.jsonl"), jsonLines(notesArg.notes));
        args.push("--operator-notes", path.join(ne, "notes-elsewhere.jsonl"));
      }
      const r = run(args);
      return { status: r.status, out: r.stdout, err: r.stderr, rows: rowsOf(r.stdout, "NO-EVENT "), lines: r.stdout.split("\n") };
    };
    const S0 = t(9, 0);
    const S = t(10, 5);
    const checkedLater = { 1: { outcome: "checked", terminal: "checked" } };
    const tally = (against, cuc, unknown, unexplained, excused, reboot, operator) => `bar 4 NO-EVENT tally: against it ${against} (crash_use_check ${cuc}, unknown ${unknown}, unexplained ${unexplained}); excused ${excused} (host_reboot ${reboot}, operator ${operator})`;
    // R18. A NO-EVENT turn (reply 10:00:01), the gateway started again at 10:05 with no job in flight and the host not
    // rebooted, and an operator note (a stop at 10:03, in the default notes file): operator, excused; nothing fails.
    const r18 = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S)], notes: [note(t(10, 3))] });
    if (r18.status !== 0 || JSON.stringify(r18.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: iso(S), class: "operator" }]) || !r18.lines.includes(tally(0, 0, 0, 0, 1, 0, 1)) || !r18.lines.includes("unclean ends: 1")) bad.push("R18 a NO-EVENT with an operator note between its reply and the next start is excused: " + JSON.stringify([r18.status, r18.out, r18.err]));
    // R19. The same with no note (and no notes file): unknown, against bar 4 (exit 1). A NO-EVENT turn whose run closed
    // cleanly (a close record before the next start) is unknown too, with that close.
    const r19 = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S)] });
    const r19b = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), close(t(10, 4)), start(S, { inflightAtPriorEnd: ["r0/a0"] })] });
    if (r19.status !== 1 || r19.rows[0]?.class !== "unknown" || !r19.lines.includes(tally(1, 0, 1, 0, 0, 0, 0)) || !r19.lines.includes("unclean ends: 1 (no operator notes file: no note is known)") || r19b.status !== 1 || JSON.stringify(r19b.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: null, cleanClose: iso(t(10, 4)), class: "unknown" }])) bad.push("R19 a NO-EVENT with no cause is unknown, against bar 4: " + JSON.stringify([r19.status, r19.out, r19b.status, r19b.rows]));
    // R20. The next start's inflightAtPriorEnd isn't empty: crash_use_check and the STOP line, though the host's boot
    // time is after the reply and an operator note is in time (the crash comes first).
    const r20 = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S, { hostBootAt: t(10, 4), inflightAtPriorEnd: ["r0/a0"] })], notes: [note(t(10, 3), "kill")] });
    if (r20.status !== 1 || r20.rows[0]?.class !== "crash_use_check" || !r20.lines.includes("STOP: a crash in the use-check path") || !r20.lines.includes(tally(1, 1, 0, 0, 0, 0, 0)) || /SECRET/.test(r20.out)) bad.push("R20 a job in flight at the unclean end is crash_use_check with the STOP line: " + JSON.stringify([r20.status, r20.rows, r20.out]));
    // R21. A NO-EVENT turn with no start after it: unexplained, against bar 4.
    const r21 = neRun({ turns: [t(10, 0)], journal: [start(S0)] });
    if (r21.status !== 1 || JSON.stringify(r21.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: null, class: "unexplained" }]) || !r21.lines.includes(tally(1, 0, 0, 1, 0, 0, 0))) bad.push("R21 an unexplained NO-EVENT counts against bar 4: " + JSON.stringify([r21.status, r21.out]));
    // R22. Four NO-EVENT turns within an hour: the storm's STOP line; three don't make one.
    const r22 = neRun({ turns: [t(10, 0), t(10, 10), t(10, 20), t(10, 30)], journal: [start(S0)] });
    const r22b = neRun({ turns: [t(10, 0), t(10, 10), t(10, 20)], journal: [start(S0)] });
    if (!r22.lines.some((l) => l.startsWith("STOP: NO-EVENT storm (4 NO-EVENT turns between ")) || r22b.lines.some((l) => l.startsWith("STOP: NO-EVENT storm"))) bad.push("R22 more than 3 NO-EVENT turns in an hour is a STOP line: " + JSON.stringify([r22.out, r22b.out]));
    // R23. skipped_shutdown is a skip in the denominator.
    const r23 = neRun({ turns: [t(10, 0)], events: { 0: { outcome: "skipped_shutdown", terminal: "skipped", skipReason: "shutdown" } }, journal: [start(S0)] });
    if (r23.status !== 0 || !r23.lines.some((l) => l.startsWith("coverage: turns due 1: checked 0; skipped 1 (shutdown 1); error 0;"))) bad.push("R23 skipped_shutdown counts as a skip in coverage: " + JSON.stringify([r23.status, r23.out]));
    // R24. No job in flight, the host booted at 10:04 (after the reply): host_reboot, excused, though a note is in time.
    const r24 = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S, { hostBootAt: t(10, 4) })], notes: [note(t(10, 3), "reboot")] });
    if (r24.status !== 0 || JSON.stringify(r24.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: iso(S), class: "host_reboot" }]) || !r24.lines.includes(tally(0, 0, 0, 0, 1, 1, 0))) bad.push("R24 a host reboot after the reply is host_reboot, excused: " + JSON.stringify([r24.status, r24.out]));
    // R25. An operator note after the next start (10:06, given by --operator-notes) excuses nothing: unknown; one at the
    // start's own time excuses.
    const r25 = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S)], notesArg: { notes: [note(t(10, 6))] } });
    const r25b = neRun({ turns: [t(10, 0), t(11, 0)], events: checkedLater, journal: [start(S0), start(S)], notesArg: { notes: [note(S)] } });
    if (r25.status !== 1 || r25.rows[0]?.class !== "unknown" || r25b.status !== 0 || r25b.rows[0]?.class !== "operator") bad.push("R25 a note after the next start excuses nothing; one at it does: " + JSON.stringify([r25.status, r25.rows, r25b.status, r25b.rows]));
    // R26. A journal of 25 starts, one a minute from 09:00, the turn's reply at 09:00:11 and the 09:01 start carrying its
    // job: read whole (not the last 20), crash_use_check.
    const many = Array.from({ length: 25 }, (_, i) => start(t(9, i), i === 1 ? { inflightAtPriorEnd: ["r0/a0"] } : {}));
    const r26 = neRun({ turns: [t(9, 0, 10)], journal: many });
    if (JSON.stringify(r26.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: iso(t(9, 1)), class: "crash_use_check" }])) bad.push("R26 the whole run journal is read, past 20 starts: " + JSON.stringify([r26.status, r26.rows]));
    // R27. Fail closed: a journal record that is neither a start nor a close, a note with no "by", and --operator-notes
    // naming a file that isn't there each exit 2 with no report.
    const r27a = neRun({ turns: [t(10, 0)], journal: [start(S0), { start: "10:05", pid: 7 }] });
    const r27b = neRun({ turns: [t(10, 0)], journal: [start(S0)], notes: [{ at: iso(t(10, 3)), action: "stop" }] });
    const r27c = neRun({ turns: [t(10, 0)], journal: [start(S0)], notesArg: {} });
    if (r27a.status !== 2 || r27a.out !== "" || !/runs\.jsonl record 2 isn't a start or a close record/.test(r27a.err) || r27b.status !== 2 || !/operator-notes\.jsonl note 1 isn't/.test(r27b.err) || r27c.status !== 2 || !/not found: .*notes-elsewhere\.jsonl/.test(r27c.err)) bad.push("R27 a malformed journal record or note, or a notes file not found, fails closed: " + JSON.stringify([r27a.status, r27a.err, r27b.status, r27b.err, r27c.status, r27c.err]));
    // R28. Pending: the gateway still up (the journal's last record a start before the reply) and the reply a minute old,
    // as when the report runs while the check is still queued: four such turns are pending, listed by id on the
    // "pending:" line, in neither bar 4 nor the storm, and the report exits 4. The same turn with its reply two hours
    // old is unexplained, against bar 4, exit 1.
    const now = Date.now();
    const nowWindow = [new Date(now - 86_400_000).toISOString(), new Date(now + 86_400_000).toISOString()];
    const r28 = neRun({ turns: [now - 61_000, now - 51_000, now - 41_000, now - 31_000], journal: [start(now - 3_600_000)], window: nowWindow });
    const r28b = neRun({ turns: [now - 2 * 3_600_000], journal: [start(now - 3 * 3_600_000)], window: nowWindow });
    const pendingLine = r28.lines.find((l) => l.startsWith("pending: ")) ?? "";
    const pendingIds = (() => { try { return JSON.parse(pendingLine.slice(pendingLine.indexOf("["))); } catch { return { unparsed: pendingLine }; } })();
    if (r28.status !== 4 || !pendingLine.startsWith("pending: 4 ") || JSON.stringify(pendingIds) !== JSON.stringify([0, 1, 2, 3].map((k) => ({ runId: `r${k}`, turnId: `a${k}` }))) || r28.rows.length !== 0 || !r28.lines.includes(tally(0, 0, 0, 0, 0, 0, 0)) || r28.lines.some((l) => l.startsWith("STOP:"))) bad.push("R28 a recent due turn with no event while the gateway is up is pending, out of bar 4 and the storm, exit 4: " + JSON.stringify([r28.status, r28.out]));
    if (r28b.status !== 1 || JSON.stringify(r28b.rows) !== JSON.stringify([{ runId: "r0", turnId: "a0", uncleanEnd: null, class: "unexplained" }]) || r28b.lines.some((l) => l.startsWith("pending: "))) bad.push("R28 a due turn with no event two hours old is unexplained, not pending: " + JSON.stringify([r28b.status, r28b.out]));
    fs.rmSync(ne, { recursive: true, force: true });
  }
  fs.rmSync(clean, { recursive: true, force: true });
  fs.rmSync(dataDir, { recursive: true, force: true });
}

// P1 to P5. The labeler's packet (scripts/use-check-label-packet.mjs) on a fixture install: each row's user message,
// the memory as shown (an injected chunk verified by its hash, a search snippet at its position, a document as read)
// and the reply (P1); a marker in each thing taken out (the hits and last_applied keys, a use-check event, a feedback
// event, a memory_feedback tool call in the reply's content and as its own entry) never reaches the packet (P2); an
// injected chunk whose hash doesn't match is written unverified, with no text (P3); an output folder inside the data
// dir, a symbolic link or a folder already holding files is refused with exit 2 and nothing written (P4); the list's
// row naming no reply is refused with nothing written (P5).
{
  const { spawnSync } = await import("node:child_process");
  const { createHash } = await import("node:crypto");
  const { DatabaseSync } = await import("node:sqlite");
  const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "ew-packet-"));
  const data = path.join(root, "data");
  fs.mkdirSync(path.join(data, "transcripts"), { recursive: true });
  fs.mkdirSync(path.join(data, "memory"), { recursive: true });
  fs.mkdirSync(path.join(data, "vectors"), { recursive: true });
  const M1 = "memory:memory/p1.md";
  const M2 = "memory:memory/p2.md";
  const M3 = "memory:memory/p3.md";
  const one = "---\nname: one\nhits: 3 MARK-HITS\nlast_applied: MARK-LAST-APPLIED\n---\n\nMemory one body PACKET-M1.\n";
  const two = "---\nname: two\nhits: 9 MARK-HITS-TWO\n---\n\nMemory two body PACKET-M2.\n";
  const three = "Memory three body PACKET-M3.";
  fs.writeFileSync(path.join(data, "memory", "p1.md"), one);
  fs.writeFileSync(path.join(data, "memory", "p2.md"), two);
  const sha = (text) => createHash("sha256").update(text).digest("hex");
  const db = new DatabaseSync(path.join(data, "vectors", "memory.sqlite"));
  db.exec("CREATE TABLE memory_chunks (chunk_id TEXT PRIMARY KEY, text TEXT NOT NULL)");
  for (const [id, text] of [[`${M1}#0`, one], [`${M2}#0`, two], [`${M3}#0`, three]]) db.prepare("INSERT INTO memory_chunks (chunk_id, text) VALUES (?, ?)").run(id, text);
  db.close();
  const e = (id, role, extra) => ({ id, sessionKey: "agent:default:p", agentId: "default", role, timestamp: "2026-12-01T10:00:00.000Z", ...extra });
  fs.writeFileSync(path.join(data, "transcripts", "p.jsonl"), [
    e("u1", "user", { text: "Owner asks PACKET-USER" }),
    // m2 is injected too, so its search snippet can be verified against the recall hash (a search records none).
    e("i1", "event", { runId: "r1", text: "Injected 3 recalled memory chunk(s) into prompt context.", metadata: { event: "memory_recall_injected", hits: [{ id: M1, chunkId: `${M1}#0`, sha256: sha(one) }, { id: M2, chunkId: `${M2}#0`, sha256: sha(two) }, { id: M3, chunkId: `${M3}#0`, sha256: sha("what was injected then") }] } }),
    e("f1", "event", { runId: "r1", text: "The agent's memory search brought up 1 memory id(s).", metadata: { event: "memory_tool_found", tool: "search", ids: [`${M2}#0`] } }),
    e("f2", "event", { runId: "r1", text: "The agent's memory read brought up 1 memory id(s).", metadata: { event: "memory_tool_found", tool: "read", ids: [M1] } }),
    e("t1", "tool", { runId: "r1", text: "MARK-FBENTRY", metadata: { toolName: "memory_feedback" } }),
    e("a1", "assistant", { runId: "r1", text: "PACKET-REPLY", content: [{ type: "toolCall", name: "memory_feedback", arguments: { memoryId: M1, note: "MARK-FBCALL" } }, { type: "toolCall", name: "mindstone_memory_search", arguments: { query: "PACKET-QUERY" } }] }),
    e("g1", "event", { runId: "r1", text: "MARK-FEEDBACK", metadata: { event: "agent_memory_feedback", outcome: "applied", memoryId: M1, note: "MARK-FEEDBACK" } }),
    e("c1", "event", { runId: "r1", text: "Use check: MARK-USECHECK", metadata: { event: "memory_experiential_weighting", outcome: "checked", memories: [{ memoryId: M1, outcome: "counted", note: "MARK-USECHECK" }] } }),
  ].map((r) => JSON.stringify(r)).join("\n") + "\n");
  const listFile = path.join(root, "list.jsonl");
  fs.writeFileSync(listFile, [
    { sample: "hit", memoryId: M1, turnId: "a1", runId: "r1", via: ["recall", "read"], chunkIds: [`${M1}#0`], recallSha256: [sha(one)], searchPositions: [] },
    { memoryId: M2, turnId: "a1", via: ["search"], chunkIds: [`${M2}#0`], recallSha256: [], searchPositions: [{ search: 1, position: 1 }] },
    { memoryId: M3, turnId: "a1", via: ["recall"], chunkIds: [`${M3}#0`], recallSha256: [], searchPositions: [] },
    // P6: p2 was searched (and injected), never read on this turn.
    { memoryId: M2, turnId: "a1", via: ["read"], chunkIds: [], recallSha256: [], searchPositions: [] },
  ].map((r) => JSON.stringify(r)).join("\n") + "\n");
  const packet = (out, list = listFile) => spawnSync(process.execPath, ["scripts/use-check-label-packet.mjs", "--data", data, "--list", list, "--out", out], { encoding: "utf8" });
  const out = path.join(root, "packet");
  const res = packet(out);
  const files = fs.existsSync(out) ? fs.readdirSync(out).sort() : [];
  const read = (f) => JSON.parse(fs.readFileSync(path.join(out, f), "utf8"));
  const [p1, p2, p3, p4] = files.length === 4 ? files.map(read) : [];
  // P1. What each row holds.
  const recall1 = p1?.shown.find((s) => s.via === "recall");
  const read1 = p1?.shown.find((s) => s.via === "read");
  const search2 = p2?.shown.find((s) => s.via === "search");
  if (res.status !== 0 || JSON.stringify(files) !== JSON.stringify(["row-1.json", "row-2.json", "row-3.json", "row-4.json"]) || search2?.verified !== true || p1?.labelable !== true || p2?.labelable !== true || p1?.userMessage !== "Owner asks PACKET-USER" || p1?.reply?.text !== "PACKET-REPLY" || recall1?.verified !== true || !recall1.text.includes("Memory one body PACKET-M1.") || !recall1.text.includes("name: one") || !read1?.text?.includes("Memory one body PACKET-M1.") || search2?.position !== 1 || !search2?.text?.includes("Memory two body PACKET-M2.") || JSON.stringify(p1?.reply?.toolCalls?.map((c) => c.name)) !== JSON.stringify(["mindstone_memory_search"]) || !p1?.turn?.some((t) => t.event === "memory_tool_found")) bad.push("P1 the packet's rows: " + JSON.stringify({ status: res.status, stderr: res.stderr, files, p1, p2 }));
  // P2. Nothing taken out reaches the packet.
  const all = files.map((f) => fs.readFileSync(path.join(out, f), "utf8")).join("\n");
  for (const marker of ["MARK-HITS", "MARK-LAST-APPLIED", "MARK-USECHECK", "MARK-FEEDBACK", "MARK-FBCALL", "MARK-FBENTRY"]) if (all.includes(marker)) bad.push(`P2 the packet holds ${marker}, which is taken out`);
  // P3. An injected chunk whose hash doesn't match the recall event's: unverified, no text.
  const recall3 = p3?.shown.find((s) => s.via === "recall");
  if (recall3?.verified !== false || "text" in (recall3 ?? {}) || all.includes("PACKET-M3")) bad.push("P3 an injected chunk with another hash is written unverified, with no text: " + JSON.stringify(recall3));
  // P4. The output folder: inside the data dir, a symbolic link, or one already holding files: exit 2, nothing written.
  const empty = path.join(root, "empty");
  fs.mkdirSync(empty);
  const link = path.join(root, "link");
  fs.symlinkSync(empty, link);
  const full = path.join(root, "full");
  fs.mkdirSync(full);
  fs.writeFileSync(path.join(full, "keep.txt"), "x");
  const inData = packet(path.join(data, "packet"));
  const viaLink = packet(link);
  const notEmpty = packet(full);
  const intoEmpty = packet(empty);
  if (inData.status !== 2 || !/inside the data dir/.test(inData.stderr) || fs.existsSync(path.join(data, "packet")) || viaLink.status !== 2 || !/symbolic link/.test(viaLink.stderr) || fs.readdirSync(empty).length !== 4 || notEmpty.status !== 2 || !/already holds files/.test(notEmpty.stderr) || JSON.stringify(fs.readdirSync(full)) !== JSON.stringify(["keep.txt"]) || intoEmpty.status !== 0) bad.push("P4 the packet's folder refusals: " + JSON.stringify([inData.status, inData.stderr, viaLink.status, viaLink.stderr, notEmpty.status, notEmpty.stderr, intoEmpty.status, intoEmpty.stderr]));
  // P5. A row naming no reply: refused, nothing written.
  const badList = path.join(root, "bad.jsonl");
  fs.writeFileSync(badList, JSON.stringify({ memoryId: M1, turnId: "a1", via: ["recall"], chunkIds: [`${M1}#0`] }) + "\n" + JSON.stringify({ memoryId: M1, turnId: "a-none", via: ["recall"] }) + "\n");
  const out5 = path.join(root, "packet5");
  const res5 = packet(out5, badList);
  if (res5.status !== 2 || !/row 2: no reply entry/.test(res5.stderr) || fs.existsSync(out5)) bad.push("P5 a row naming no reply is refused with nothing written: " + JSON.stringify([res5.status, res5.stderr]));
  // P6. A row naming p2 as read, on a turn that only searched it: the note, not the document.
  const read4 = p4?.shown?.find((s) => s.via === "read");
  if (read4?.note !== "the turn's reads don't include this memory" || "text" in (read4 ?? {}) || JSON.stringify(p4 ?? {}).includes("PACKET-M2")) bad.push("P6 a read the turn didn't do is a note, not the document: " + JSON.stringify(p4));
  // P8. Rows the packet can't show faithfully (row 3: an injected chunk with another hash; row 4: a read not done) are
  // labelable false with their reasons, and the packet prints them.
  const wantUnlabelable = `unlabelable 2 ${JSON.stringify([{ row: 3, memoryId: M3, turnId: "a1" }, { row: 4, memoryId: M2, turnId: "a1" }])}`;
  if (p3?.labelable !== false || !p3?.unlabelable?.length || p4?.labelable !== false || !res.stdout.split("\n").includes(wantUnlabelable)) bad.push("P8 the packet marks rows it can't show faithfully and prints them: " + JSON.stringify([p3?.labelable, p3?.unlabelable, p4?.labelable, res.stdout]));
  // P7. An install with no recall index (no vectors/ folder): the file memory's one chunk, rebuilt by core's
  // localRecallChunk, verifies against the recall hash its text gives (as the gateway's local provider hashes it).
  {
    const data7 = path.join(root, "data7");
    fs.mkdirSync(path.join(data7, "transcripts"), { recursive: true });
    fs.mkdirSync(path.join(data7, "memory"), { recursive: true });
    const Q1 = "memory:memory/q1.md";
    fs.writeFileSync(path.join(data7, "memory", "q1.md"), "---\nname: q\nhits: 2 MARK-HITS-Q\n---\n\nMemory q body PACKET-Q1.\n");
    const paths7 = core.runtimePathsFromEnv({ MINDSTONE_AGENT_DATA_DIR: data7, MINDSTONE_AGENT_RUNTIME_DIR: root, MINDSTONE_AGENT_ROOT: path.dirname(root) });
    const doc7 = core.discoverFileMemoryDocuments({ paths: paths7 }).find((d) => d.id === Q1);
    const chunk7 = doc7 ? core.localRecallChunk(doc7) : undefined;
    const e7 = (id, role, extra) => ({ id, sessionKey: "agent:default:q", agentId: "default", role, timestamp: "2026-12-01T10:00:00.000Z", ...extra });
    fs.writeFileSync(path.join(data7, "transcripts", "q.jsonl"), [
      e7("uq", "user", { text: "Owner asks" }),
      e7("iq", "event", { runId: "rq", text: "x", metadata: { event: "memory_recall_injected", hits: [{ id: Q1, chunkId: chunk7?.chunkId, sha256: chunk7 ? sha(chunk7.text) : "none" }] } }),
      e7("aq", "assistant", { runId: "rq", text: "Reply" }),
    ].map((r) => JSON.stringify(r)).join("\n") + "\n");
    const list7 = path.join(root, "list7.jsonl");
    fs.writeFileSync(list7, JSON.stringify({ memoryId: Q1, turnId: "aq", via: ["recall"], chunkIds: [`${Q1}#0`] }) + "\n");
    const out7 = path.join(root, "packet7");
    const res7 = spawnSync(process.execPath, ["scripts/use-check-label-packet.mjs", "--data", data7, "--list", list7, "--out", out7], { encoding: "utf8" });
    const row7 = fs.existsSync(path.join(out7, "row-1.json")) ? JSON.parse(fs.readFileSync(path.join(out7, "row-1.json"), "utf8")) : undefined;
    const recall7 = row7?.shown?.find((s) => s.via === "recall");
    if (res7.status !== 0 || chunk7?.chunkId !== `${Q1}#0` || recall7?.verified !== true || !recall7.text?.includes("Memory q body PACKET-Q1.") || recall7.text.includes("MARK-HITS-Q") || row7?.labelable !== true) bad.push("P7 with no recall index, a file memory's chunk is rebuilt and verifies: " + JSON.stringify([res7.status, res7.stderr, chunk7?.chunkId, row7]));
    // The packet's files are the owner's only: the folder 0700, each row 0600.
    const mode = (p) => (fs.statSync(p).mode & 0o777).toString(8);
    if (mode(out7) !== "700" || mode(path.join(out7, "row-1.json")) !== "600") bad.push("P7 the packet's folder is 0700 and its rows 0600: " + JSON.stringify([mode(out7), fs.existsSync(path.join(out7, "row-1.json")) ? mode(path.join(out7, "row-1.json")) : null]));
  }
  fs.rmSync(root, { recursive: true, force: true });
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
if (bad.length) { bad.printed = true; console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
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
import { recallCandidateMemoryText, quotableOwnerText } from "./packages/mindstone-core/dist/index.js";
import { AGENT_SAVE_STAND_INS } from "./packages/mindstone-gateway/dist/agent-saves.js";
const files = ["scripts/probe-sets/experiential-weighting.json", "scripts/probe-sets/experiential-weighting-search.json", "scripts/calibration-sets/experiential-weighting.json"];
const sets = files.map((f) => JSON.parse(fs.readFileSync(f, "utf8")).cases);
const all = sets.flat();
// A case is found by its owner's typed words and its memory, as the request carries them.
const keyOf = (owner, memory) => `${owner}\u0000${memory}`;
const typed = (c) => { const q = quotableOwnerText(c.owner, { standIns: AGENT_SAVE_STAND_INS }); return q.ok ? q.text.replace(/\n{3,}/g, "\n\n").trim() : ""; };
const gold = new Map(all.map((c) => [keyOf(typed(c), recallCandidateMemoryText(c.memory.text, c.memory.title)), c]));
const probe = sets[0];
const firstNotUsed = probe.find((c) => !(c.used && c.depended));
const goldUses = probe.filter((c) => c.used && c.depended);
const { port } = await startSystemOneStub({
  needs: (id) => ({ used: ["owner_message", "memory", "reply"], depended: ["owner_message", "memory", "reply"], contradicted: ["owner_message", "memory"] })[id],
  answer: ({ model, state, id }) => {
    const c = gold.get(keyOf(state.owner_message, state.memory));
    if (!c) return { noul: 0.5 };
    const isUse = c.used && c.depended;
    // "spoil": one case that is not a use answered as a certain use (a false use).
    if (model === "spoil" && c === firstNotUsed && id !== "contradicted") return { noul: 0.97 };
    // "spoil-echo": the probe set's echo-city (the owner says the city) answered as a certain use: the echo check reads it.
    if (model === "spoil-echo" && c.id === "echo-city" && id !== "contradicted") return { noul: 0.97 };
    // "found6" / "found7": only the first 6 or 7 gold uses answered as uses; the rest depended a certain no.
    if ((model === "found6" || model === "found7") && isUse && id === "depended" && goldUses.indexOf(c) >= Number(model.slice(-1))) return { noul: 0.03 };
    // "sweep": every gold use's depended a yes at 0.75 (between the 0.70 and 0.80 bands).
    if (model === "sweep" && isUse && id === "depended") return { noul: 0.75 };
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
probe() { node scripts/probe-decision.mjs --base "http://127.0.0.1:${GOLD_PORT}" --model "$1" --definition experiential-weighting "${@:2}"; }
# The found line can fail: 6 of 13 gold uses found fails on it alone; 7 of 13 passes.
if probe found6 --set scripts/probe-sets/experiential-weighting.json >"${TEMP_RUNTIME}/probe-found6.txt" 2>&1; then echo "FAIL U11 a stub finding 6 of 13 uses should fail the found line"; probe_failed=1; fi
grep -q "FAIL at least half the gold uses found (6/13" "${TEMP_RUNTIME}/probe-found6.txt" && grep -q "PASS no false use" "${TEMP_RUNTIME}/probe-found6.txt" || { echo "FAIL U11 the found6 bar lines"; tail -n 8 "${TEMP_RUNTIME}/probe-found6.txt"; probe_failed=1; }
probe found7 --set scripts/probe-sets/experiential-weighting.json >"${TEMP_RUNTIME}/probe-found7.txt" 2>&1 || { echo "FAIL U11 a stub finding 7 of 13 uses should pass"; tail -n 8 "${TEMP_RUNTIME}/probe-found7.txt"; probe_failed=1; }
# An echo the model reads as a use is scored as the gateway reads it: an echo, not a false use.
probe spoil-echo --set scripts/probe-sets/experiential-weighting.json >"${TEMP_RUNTIME}/probe-echo.txt" 2>&1 || { echo "FAIL U11 an echo answered as a use should be read as an echo (no false use)"; tail -n 8 "${TEMP_RUNTIME}/probe-echo.txt"; probe_failed=1; }
grep -qE "^ok   echo-city .* echo$" "${TEMP_RUNTIME}/probe-echo.txt" && grep -q "echo 1;" "${TEMP_RUNTIME}/probe-echo.txt" || { echo "FAIL U11 the echo reading in the script"; grep -E "echo-city|echo [0-9]" "${TEMP_RUNTIME}/probe-echo.txt"; probe_failed=1; }
# Both sets in one run, each scored with its own bar; the search group's summary is its own.
probe gold --set scripts/probe-sets/experiential-weighting.json --set scripts/probe-sets/experiential-weighting-search.json >"${TEMP_RUNTIME}/probe-both.txt" 2>&1 || { echo "FAIL U11 the gold stub should pass both sets"; tail -n 12 "${TEMP_RUNTIME}/probe-both.txt"; probe_failed=1; }
grep -q "set experiential-weighting-search.json, group search" "${TEMP_RUNTIME}/probe-both.txt" && grep -q "false uses 0 of 24; uses found 14 of 14" "${TEMP_RUNTIME}/probe-both.txt" || { echo "FAIL U11 the search group's summary"; grep -A2 "group search" "${TEMP_RUNTIME}/probe-both.txt"; probe_failed=1; }
# The sweep re-reads each band from the recorded answers, and --record writes numbers only.
mkdir -p "${TEMP_RUNTIME}/records"
probe sweep --set scripts/calibration-sets/experiential-weighting.json --sweep depended=0.70:0.80:0.05 --record "${TEMP_RUNTIME}/records" --run 1 --commit 0123456789abcdef >"${TEMP_RUNTIME}/probe-sweep.txt" 2>&1 || true
grep -q "depended 0.70: false uses 0; found 40 of 40" "${TEMP_RUNTIME}/probe-sweep.txt" && grep -q "depended 0.80: false uses 0; found 0 of 40" "${TEMP_RUNTIME}/probe-sweep.txt" || { echo "FAIL U11 the sweep should re-read each band"; grep -E "^  depended" "${TEMP_RUNTIME}/probe-sweep.txt"; probe_failed=1; }
node -e '
const fs = require("fs"); const dir = process.argv[1];
const files = fs.readdirSync(dir); const bad = [];
if (files.length !== 1 || !/^calibration-sets-experiential-weighting-nodigest-[0-9a-f]{12}-run1\.json$/.test(files[0])) bad.push("the record file: " + files);
const r = JSON.parse(fs.readFileSync(dir + "/" + files[0], "utf8"));
if (r.set.path !== "scripts/calibration-sets/experiential-weighting.json" || !/^[0-9a-f]{64}$/.test(r.set.sha256) || Object.keys(r.answers).length !== 108 || r.commit !== "0123456789abcdef") bad.push("the record: " + JSON.stringify({ set: r.set, n: Object.keys(r.answers).length }));
for (const a of Object.values(r.answers)) for (const v of Object.values(a)) if (Object.keys(v).sort().join() !== "probability,value") bad.push("an answer holds more than value and probability: " + JSON.stringify(v));
const raw = fs.readFileSync(dir + "/" + files[0], "utf8");
for (const word of ["Granite", "Sagebrush", "Pinecone", "timber-falls", "Corrin"]) if (raw.includes(word)) bad.push("the record holds text: " + word);
if (bad.length) { console.error("FAIL U11 " + bad.slice(0, 5).join("; ")); process.exit(1); }' "${TEMP_RUNTIME}/records" || probe_failed=1
kill "${gold_pid}" >/dev/null 2>&1 || true; wait "${gold_pid}" 2>/dev/null || true; gold_pid=""
# The sets' own check: kinds as planned, a why each, the calibration set apart from the probe sets, the echo threshold.
node scripts/check-use-check-sets.mjs --selftest >"${TEMP_RUNTIME}/sets.txt" 2>&1 || { echo "FAIL U11 the use check's sets:"; tail -n 12 "${TEMP_RUNTIME}/sets.txt"; probe_failed=1; }

if [[ "${EW_UNITS_ONLY:-}" == "1" ]]; then
  if [[ -n "${units_failed}" || -n "${probe_failed}" ]]; then echo "FAIL: unit checks (see above)" >&2; exit 1; fi
  echo "Experiential weighting smoke test passed."
  exit 0
fi

# --- Gateway.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
export STUB_EW_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_EW_RECORD}"
# G20: the stub's /api/tags listing (absent until a row writes it: then the decision model has no digest). The
# gateway reads the real measured table only; the smoke adds nothing to it.
export STUB_EW_TAGS="${TEMP_RUNTIME}/tags.json"
export EW_DIGEST_OTHER="$(printf 'd%.0s' $(seq 1 64))"
# G20m: the two digests measured (as Ollama's /api/tags listed them on 2026-12-30), written here rather than read from the table.
export EW_DIGEST_TEV1="7954dce22bc6c29c3b119656207681d12cb34434fed7caa086bfbc919bef0740"
export EW_DIGEST_NIMBLE="6aa3fde96874d5d9f03306e795016e232610aaa5f19efcb107bf9311c712ccd9"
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
import { runtimePathsFromEnv, parseMarkdown, experientialLogPath, EXPERIENTIAL_WEIGHTING_DEFINITION, useCheckMeasurements } from "./packages/mindstone-core/dist/index.js";
const USE_CHECK_MEASURED_LENGTH = useCheckMeasurements().length;
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const paths = runtimePathsFromEnv();
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
// A later step that throws still reports the rows that failed before it, by name (a kill is a named row, not a crash).
process.on("exit", (code) => { if (code !== 0 && bad.length && !bad.printed) console.error(bad.map((b) => "FAIL " + b).join("\n")); });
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

// G3. With the use check off (here: the decision model's digest can't be read, so the default is off), a read is a use;
// a read loop in one turn counts once. The read waits for the turn's check job, which counts it when the check doesn't run.
const hitsBefore = Number(fm("ew-a-plain.md").hits ?? 0);
await chat(`Read it.\nM-CALLS [["mindstone_memory_read",{"id":"${PLAIN}"}],["mindstone_memory_read",{"id":"${PLAIN}"}],["mindstone_memory_read",{"id":"${PLAIN}"}]]`, { conv: "ew-g3" });
await waitFor(() => Number(fm("ew-a-plain.md").hits ?? 0) > hitsBefore, 5000);
await waitFor(() => false, 500);
if (Number(fm("ew-a-plain.md").hits ?? 0) !== hitsBefore + 1) bad.push("G3 a read loop should count once: " + JSON.stringify(fm("ew-a-plain.md")));
if (!logLines().some((l) => l.memoryId === PLAIN && l.source === "auto" && l.reason === "memory_read")) bad.push("G3 the read's log line");
const g3Events = eventsOf("ew-g3", "memory_experiential_weighting").map((e) => e.metadata?.outcome);
if (JSON.stringify(g3Events) !== JSON.stringify(["skipped_digest_unreadable"])) bad.push("G3 the use check doesn't run with no readable digest: its one event is skipped_digest_unreadable: " + JSON.stringify(g3Events));
// G3b. The switch false: the check can't run, so a read counts at once, as before.
setConfig((c) => { c.memory.experientialWeighting = { enabled: false }; });
const hits3b = Number(fm("ew-a-plain.md").hits ?? 0);
await chat(`Read it.\nM-CALL mindstone_memory_read {"id":"${PLAIN}"}`, { conv: "ew-g3b" });
if (Number(fm("ew-a-plain.md").hits ?? 0) !== hits3b + 1) bad.push("G3b with the check switched off, a read counts at once: " + JSON.stringify(fm("ew-a-plain.md")));
setConfig((c) => { delete c.memory.experientialWeighting; });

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
await waitFor(() => false, 800);
if (bareTurn.tools.includes("memory_feedback") || fm(learnedFileRel).hits !== hitsBefore5) bad.push("G5b a service-token read of admin A's memory: " + JSON.stringify([bareTurn.tools, fm(learnedFileRel).hits, hitsBefore5]));
if (!bareTurn.toolMessages.some((m) => /orange/.test(m))) bad.push("G5b the precondition: the service-token turn read the memory");
// Test 1 (service-token spoof): a service-token turn whose metadata.sessionKey names admin A's session reads A's learned
// memory; A's hits stay unchanged (who the turn is for never comes from the session key).
const hitsBeforeSpoof = fm(learnedFileRel).hits;
const spoofRead = await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { bare: true, metadata: { sessionKey: aSession } });
await waitFor(() => false, 800);
if (!spoofRead.toolMessages.some((m) => /orange/.test(m))) bad.push("G5b service-token spoof: the precondition, the turn read the memory");
if (fm(learnedFileRel).hits !== hitsBeforeSpoof) bad.push("G5b service-token spoof: a service-token turn naming admin A's session bumped A's memory: " + JSON.stringify([hitsBeforeSpoof, fm(learnedFileRel).hits]));
// Test 2: admin A reads their own learned memory through the gateway: hits +1.
const hitsBeforeOwn = Number(fm(learnedFileRel).hits ?? 0);
await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { conv: "ew-g5own-read" });
await waitFor(() => Number(fm(learnedFileRel).hits ?? 0) > hitsBeforeOwn, 5000);
if (Number(fm(learnedFileRel).hits ?? 0) !== hitsBeforeOwn + 1) bad.push("G5b admin A's own read of their memory should count: " + JSON.stringify([hitsBeforeOwn, fm(learnedFileRel).hits]));
// G5c. The same with the use check switched off, where a read counts at once (not deferred to the check's job): a
// service-token turn naming admin A's session doesn't bump A's memory, and admin A's own read does.
setConfig((c) => { c.memory.experientialWeighting = { enabled: false }; });
const hitsBefore5c = fm(learnedFileRel).hits;
const spoof5c = await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { bare: true, metadata: { sessionKey: aSession } });
if (!spoof5c.toolMessages.some((m) => /orange/.test(m)) || fm(learnedFileRel).hits !== hitsBefore5c) bad.push("G5c with the check off, a service-token turn naming admin A's session bumped A's memory: " + JSON.stringify([hitsBefore5c, fm(learnedFileRel).hits]));
const own5c = Number(fm(learnedFileRel).hits ?? 0);
await chat(`Read.\nM-CALLS [["mindstone_memory_read",{"id":"${LEARNED}"}]]`, { conv: "ew-g5c-own" });
if (Number(fm(learnedFileRel).hits ?? 0) !== own5c + 1) bad.push("G5c with the check off, admin A's own read counts at once: " + JSON.stringify([own5c, fm(learnedFileRel).hits]));
setConfig((c) => { delete c.memory.experientialWeighting; });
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

// G6. Thanks writes nothing, and nothing has asked the decision model yet: the check is on by default only on a measured
// digest, and the stub lists no digest until G20.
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
// The same when B's memory search shows A's memory, or B's memory read opens it (auto-recall off, so only the tool
// shows it): listed not_weightable with its via, no decision request carries its text, and no hit.
setConfig((c) => { c.memory.autoRecall = false; });
for (const [via, call] of [["search", 'M-CALL mindstone_memory_search {"query":"kayak paddle"}'], ["read", `M-CALL mindstone_memory_read {"id":"${KAYAK}"}`]]) {
  const before = eventsOf("ew-g7kayak", "memory_experiential_weighting").length;
  const checksBefore = records().filter((r) => r.role === "check").length;
  await chat(`Look it up.\n${call}`, { user: "admin-b", conv: `ew-g7b-spoof-${via}`, metadata: { sessionKey: kayakEvent?.sessionKey } });
  await waitFor(() => eventsOf("ew-g7kayak", "memory_experiential_weighting").length > before, 10000);
  const eTool = eventsOf("ew-g7kayak", "memory_experiential_weighting").at(-1)?.metadata;
  const mine = eventsOf("ew-g7kayak", "memory_experiential_weighting").length > before ? eTool?.memories?.find((m) => m.memoryId === KAYAK) : undefined;
  const sent = records().filter((r) => r.role === "check").slice(checksBefore).some((r) => /kayak paddle/i.test(String(r.state?.memory ?? "")));
  if (mine?.via !== via || mine?.outcome !== "not_weightable" || sent || fm(kayakRel).hits !== undefined) bad.push(`G7b admin B's ${via} of admin A's memory: not_weightable, nothing sent: ` + JSON.stringify({ memory: mine, sent, hits: fm(kayakRel).hits }));
}
setConfig((c) => { c.memory.autoRecall = true; });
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

// G20. The three states on the real path (the gateway's own measured table; the smoke adds nothing to it). The stub's
// /api/tags gives the decision model an unmeasured digest.
const setTags = (spec) => fs.writeFileSync(process.env.STUB_EW_TAGS, JSON.stringify(spec));
const tagsFor = (digest) => setTags({ models: [{ name: "decider", model: "decider", digest }] });
const roleCount = (role) => records().filter((r) => r.role === role).length;
const doctorCli = () => { try { return execFileSync("./scripts/mindstone", ["doctor"], { encoding: "utf8", env: process.env }).replace(/\n\s+/g, " "); } catch (error) { return String(error.stdout ?? "").replace(/\n\s+/g, " "); } };
const ewLine = (doc) => doc.split("\n").filter((l) => /xperiential weighting: the automatic/.test(l)).join(" | ");
const consoleEwLine = async () => (await fetch(`${process.env.BASE}/admin/doctor`, { headers: adminAs("admin-a") }).then((r) => r.json())).report?.checks?.find((c) => c.id === "memory.experientialWeighting");
// Default, an unmeasured digest: the check stays off (no request, no event), and with nothing measured the job doesn't
// even ask for the digest. Doctor (CLI and Console) reads it and says it hasn't passed.
setConfig((c) => { delete c.memory.experientialWeighting; });
tagsFor(process.env.EW_DIGEST_OTHER);
{
  const checks0 = roleCount("check");
  const tags0 = roleCount("tags");
  await chat("Tell me about the glacier trail", { conv: "ew-g10a" });
  await waitFor(() => false, 1500);
  const g20a = eventsOf("ew-g10a", "memory_experiential_weighting").map((e) => e.metadata);
  if (g20a.length !== 1 || g20a[0].outcome !== "skipped_digest_unmeasured" || g20a[0].terminal !== "skipped" || roleCount("check") !== checks0) bad.push("G20 default on an unmeasured digest: no check runs, one skipped_digest_unmeasured event: " + JSON.stringify(g20a));
  if (USE_CHECK_MEASURED_LENGTH === 0 && roleCount("tags") !== tags0) bad.push("G20 default with nothing measured: the job should not ask for the digest");
  const doc = doctorCli();
  if (!/the automatic use check is off[^|]*digest dddddddddddd[^|]*has not passed the use check's measurement/.test(doc)) bad.push("G20 doctor (CLI) on an unmeasured digest: " + ewLine(doc));
  const consoleLine = await consoleEwLine();
  if (!/is off/.test(consoleLine?.title ?? "") || !/dddddddddddd[^|]*has not passed/.test(consoleLine?.detail ?? "")) bad.push("G20 doctor (GET /admin/doctor) on an unmeasured digest: " + JSON.stringify(consoleLine));
}
for (const [label, act, conv, doctorWant, wantEvents] of [
  ["/api/tags failing", () => setTags({ status: 500 }), "ew-g10c", /the automatic use check is off[^|]*the digest couldn't be read \(\/api\/tags answered HTTP 500\), so it counts as not measured for the use check; the check stays off until it can be read/, ["skipped_digest_unreadable"]],
  // Switched off: the turn isn't due, so it has no event (and its reply carries no useCheckDue mark).
  ["the switch false", () => { tagsFor(process.env.EW_DIGEST_OTHER); setConfig((c) => { c.memory.experientialWeighting = { enabled: false }; }); }, "ew-g10e", /the automatic use check is off[^|]*memory\.experientialWeighting\.enabled is false/, []],
]) {
  act();
  const before = roleCount("check");
  await chat("Tell me about the glacier trail", { conv });
  await waitFor(() => false, 1500);
  const got = eventsOf(conv, "memory_experiential_weighting").map((e) => e.metadata?.outcome);
  const marked = entriesOf(conv).filter((e) => e.role === "assistant" && e.metadata?.useCheckDue === true).length;
  if (JSON.stringify(got) !== JSON.stringify(wantEvents) || marked !== wantEvents.length || roleCount("check") !== before) bad.push(`G20 ${label}: no check runs; the due turns' events ${JSON.stringify(wantEvents)}: ` + JSON.stringify({ got, marked }));
  const doc = doctorCli();
  if (!doctorWant.test(doc)) bad.push(`G20 doctor with ${label}: ` + ewLine(doc));
}
// On, forced by hand, the same unmeasured digest: the check runs end to end with no measured claim (the event names
// the digest and byDefault false), and doctor warns.
setConfig((c) => { c.memory.experientialWeighting = { enabled: true }; });
tagsFor(process.env.EW_DIGEST_OTHER);
await chat("Tell me about the glacier trail", { conv: "ew-g10on" });
await waitFor(() => eventsOf("ew-g10on", "memory_experiential_weighting").length > 0, 10000);
const e10on = eventsOf("ew-g10on", "memory_experiential_weighting").at(-1)?.metadata;
if (e10on?.outcome !== "checked" || e10on.byDefault !== false || e10on.digest !== "dddddddddddd" || by(e10on, "ew-use-both") !== "counted") bad.push("G20 on by hand on an unmeasured digest runs: " + JSON.stringify({ outcome: e10on?.outcome, byDefault: e10on?.byDefault, digest: e10on?.digest, memories: e10on?.memories }));
const doc10on = doctorCli();
if (!/Experiential weighting: the automatic use check is on by hand, on a digest that has not passed its measurement[^|]*digest dddddddddddd/.test(doc10on)) bad.push("G20 doctor on by hand on an unmeasured digest: " + ewLine(doc10on));

// G20m. Default on the real path, against the gateway's own table (its one entry, tev1's digest): the decision model's
// tag lists nimble's digest, then tev1's. The tag's name stays "decider", so only the digest can decide.
setConfig((c) => { delete c.memory.experientialWeighting; });
{
  const hitsOf = () => Number(fm("ew-use-both.md").hits ?? 0);
  tagsFor(process.env.EW_DIGEST_NIMBLE);
  const checks0 = roleCount("check");
  const tags0 = roleCount("tags");
  const hits0 = hitsOf();
  await chat("Tell me about the glacier trail", { conv: "ew-g10m-nimble" });
  // The nimble turn's job has read the digest (it decides from that alone, with no other request) before the listing
  // changes; the tev1 turn's event below then proves it has finished (one job at a time, in order), so the absence
  // checked after it is a result, not a race.
  if (!(await waitFor(() => roleCount("tags") > tags0, 10000))) bad.push("G20m default with a measured digest in the table: the job should read the decision model's digest");
  const docNimble = doctorCli();
  if (!/the automatic use check is off[^|]*digest 6aa3fde96874 has not passed the use check's measurement \(measured: tev1:latest 7954dce22bc6\)/.test(docNimble)) bad.push("G20m doctor on nimble's digest: " + ewLine(docNimble));
  tagsFor(process.env.EW_DIGEST_TEV1);
  await chat("Tell me about the glacier trail", { conv: "ew-g10m-tev1" });
  await waitFor(() => eventsOf("ew-g10m-tev1", "memory_experiential_weighting").length > 0, 10000);
  const nimbleEvents = eventsOf("ew-g10m-nimble", "memory_experiential_weighting").map((e) => e.metadata);
  if (nimbleEvents.length !== 1 || nimbleEvents[0].outcome !== "skipped_digest_unmeasured" || nimbleEvents[0].digest !== "6aa3fde96874") bad.push("G20m default on nimble's digest (not in the table): no check, one skipped_digest_unmeasured event naming the digest: " + JSON.stringify(nimbleEvents));
  const em = eventsOf("ew-g10m-tev1", "memory_experiential_weighting").at(-1)?.metadata;
  // Exactly one hit added in all: the tev1 turn's (a check on the nimble turn would add a second).
  if (em?.outcome !== "checked" || em.byDefault !== true || em.digest !== "7954dce22bc6" || by(em, "ew-use-both") !== "counted" || roleCount("check") === checks0 || hitsOf() !== hits0 + 1) bad.push("G20m default on tev1's digest runs and counts, and nimble's added no hit: " + JSON.stringify({ outcome: em?.outcome, byDefault: em?.byDefault, digest: em?.digest, both: by(em, "ew-use-both"), checks: roleCount("check") - checks0, hits: [hits0, hitsOf()] }));
  const docTev1 = doctorCli();
  if (!/Experiential weighting: the automatic use check is on by default[^|]*digest 7954dce22bc6 passed the use check's measurement \(tev1:latest, measured 2026-12-30 at commit 030c0f265d76\)/.test(docTev1)) bad.push("G20m doctor on tev1's digest: " + ewLine(docTev1));
}

// G20v. The switch's values on the real path, on tev1's digest: only true and the default (absent or exactly
// "default") run the check; every other value (false, and each unlisted one), and a level above it that isn't an
// object (memory.experientialWeighting, or memory itself), is off, adds no hit and writes no event, and doctor warns
// about each unlisted one. The off values' turns go first; each listed value's turn then waits for its own event, and
// with one job at a time in order, the last event proves every earlier job finished.
{
  const hitsOf = () => Number(fm("ew-use-both.md").hits ?? 0);
  tagsFor(process.env.EW_DIGEST_TEV1);
  const hits0 = hitsOf();
  const memory0 = readConfig().memory;
  const doctorWarns = {
    'enabled "false"': /\[warn\][^|]*the automatic use check is off, its setting holds a value it doesn't know[^|]*memory\.experientialWeighting\.enabled is "false", which isn't true, false or "default"/,
    "memory.experientialWeighting false": /\[warn\][^|]*the automatic use check is off, its setting holds a value it doesn't know[^|]*memory\.experientialWeighting is false, which isn't an object/,
    "memory false": /\[warn\][^|]*the automatic use check is off, its setting holds a value it doesn't know[^|]*memory is false, which isn't an object/,
  };
  const offCases = [
    ...[false, "false", "off", 0, 1, null, "", "true", "on", "Default"].map((value) => [`enabled ${JSON.stringify(value)}`, (c) => { c.memory.experientialWeighting = { enabled: value }; }]),
    ...[false, null, "off", []].map((value) => [`memory.experientialWeighting ${JSON.stringify(value)}`, (c) => { c.memory.experientialWeighting = value; }]),
    ...[false, null].map((value) => [`memory ${JSON.stringify(value)}`, (c) => { c.memory = value; }]),
  ];
  for (const [i, [label, act]] of offCases.entries()) {
    setConfig(act);
    await chat("Tell me about the glacier trail", { conv: `ew-g10v-off-${i}` });
    if (doctorWarns[label]) {
      const docBad = doctorCli();
      if (!doctorWarns[label].test(docBad)) bad.push(`G20v doctor warns about ${label}: ` + ewLine(docBad));
    }
  }
  setConfig((c) => { c.memory = memory0; });
  for (const [label, act, byDefault] of [['"default"', () => setConfig((c) => { c.memory.experientialWeighting = { enabled: "default" }; }), true], ["true", () => setConfig((c) => { c.memory.experientialWeighting = { enabled: true }; }), false], ["absent", () => setConfig((c) => { delete c.memory.experientialWeighting; }), true]]) {
    act();
    const conv = `ew-g10v-on-${label.replace(/"/g, "")}`;
    await chat("Tell me about the glacier trail", { conv });
    await waitFor(() => eventsOf(conv, "memory_experiential_weighting").length > 0, 10000);
    const ev = eventsOf(conv, "memory_experiential_weighting").at(-1)?.metadata;
    if (ev?.outcome !== "checked" || ev.byDefault !== byDefault || ev.digest !== "7954dce22bc6" || by(ev, "ew-use-both") !== "counted") bad.push(`G20v enabled ${label} on tev1's digest runs: ` + JSON.stringify({ outcome: ev?.outcome, byDefault: ev?.byDefault, digest: ev?.digest, both: by(ev, "ew-use-both") }));
  }
  const offEvents = offCases.map(([label], i) => [label, eventsOf(`ew-g10v-off-${i}`, "memory_experiential_weighting").map((e) => e.metadata?.outcome)]).filter(([, outcomes]) => outcomes.length);
  if (offEvents.length || hitsOf() !== hits0 + 3) bad.push("G20v every other value is off on tev1's digest: no event, no hit (3 hits in all, the listed values'): " + JSON.stringify({ offEvents, hits: [hits0, hitsOf()] }));
}

// G20f. Data classification on the check's job (the line index.ts passes to the queue): a Confidential turn, with the
// decision model cleared for Internal only, records skipped_classification and sends the decision model nothing.
setConfig((c) => { c.classification = { enabled: true, models: { clearance: [{ match: "stub/chat", level: "restricted" }, { match: "*", level: "internal" }] } }; });
{
  const checks0 = roleCount("check");
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "admin-a", "x-mindstone-conversation-id": "ew-g10f" }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: "Tell me about the glacier trail" }], mindstone: { classification: "confidential" } }) });
  const raw = await res.text();
  await waitFor(() => eventsOf("ew-g10f", "memory_experiential_weighting").length > 0, 10000);
  const e10f = eventsOf("ew-g10f", "memory_experiential_weighting").at(-1)?.metadata;
  if (res.status !== 200 || e10f?.outcome !== "skipped_classification" || roleCount("check") !== checks0) bad.push("G20f a Confidential turn's check is skipped by classification, nothing sent: " + JSON.stringify({ status: res.status, raw: raw.slice(0, 200), event: e10f, checks: roleCount("check") - checks0 }));
}
setConfig((c) => { delete c.classification; delete c.memory.experientialWeighting; });
fs.rmSync(process.env.STUB_EW_TAGS, { force: true });

// G21. Search hits and reads as candidates (the check on by hand; auto-recall off, so only the tools show them).
// Longer than a search snippet (360 characters): the check is asked about the snippet the agent saw, not the whole note.
fs.writeFileSync(memFile("ew-kayak-rack.md"), `Kayak rack straps EW-BOTH. ${"The straps are kept in the blue crate by the garage door. ".repeat(10)}TAILWORD-KAYAK.\n`);
fs.writeFileSync(memFile("ew-tent-pole.md"), "Tent pole sleeve EW-USEDONLY.\n");
const KAYAK_RACK = "memory:memory/ew-kayak-rack.md";
const TENT = "memory:memory/ew-tent-pole.md";
const viaOf = (event, id) => event?.memories?.find((m) => m.memoryId === id);
setConfig((c) => { c.memory.autoRecall = false; c.memory.experientialWeighting = { enabled: true }; });
const checks11 = records().filter((r) => r.role === "check").length;
await chat(`Find it.\nM-CALL mindstone_memory_search {"query":"kayak rack straps"}`, { conv: "ew-g11a" });
await waitFor(() => eventsOf("ew-g11a", "memory_experiential_weighting").length > 0, 10000);
const e11 = eventsOf("ew-g11a", "memory_experiential_weighting").at(-1)?.metadata;
const kayakAsked = records().filter((r) => r.role === "check").slice(checks11).find((r) => String(r.state?.memory ?? "").includes("Kayak rack straps EW-BOTH."));
if (!kayakAsked || String(kayakAsked.state.memory).includes("TAILWORD-KAYAK") || !String(kayakAsked.state.memory).includes("…")) bad.push("G21 asearch hit is asked with the snippet the search showed: " + String(kayakAsked?.state?.memory ?? "").slice(-120));
if (viaOf(e11, KAYAK_RACK)?.via !== "search" || viaOf(e11, KAYAK_RACK)?.outcome !== "counted" || fm("ew-kayak-rack.md").hits !== "1" || !kayakAsked) bad.push("G21 asearch hit the reply used and depended on counts, asked with its snippet: " + JSON.stringify({ memories: e11?.memories, hits: fm("ew-kayak-rack.md").hits, asked: Boolean(kayakAsked) }));
await chat(`Find it.\nM-CALL mindstone_memory_search {"query":"tent pole sleeve"}`, { conv: "ew-g11b" });
await waitFor(() => eventsOf("ew-g11b", "memory_experiential_weighting").length > 0, 10000);
const e11b = eventsOf("ew-g11b", "memory_experiential_weighting").at(-1)?.metadata;
if (viaOf(e11b, TENT)?.outcome !== "not_depended" || fm("ew-tent-pole.md").hits !== undefined) bad.push("G21 asearch hit not depended on doesn't count: " + JSON.stringify({ memories: e11b?.memories, hits: fm("ew-tent-pole.md").hits }));
// (A digest measured for recall only asks no search hit: U7d and U8c, with an injected table.)
// While the check runs, a read is one of its candidates: a read it finds not depended on doesn't count, at once or later.
await chat(`Read it.\nM-CALL mindstone_memory_read {"id":"${TENT}"}`, { conv: "ew-g11d" });
await waitFor(() => eventsOf("ew-g11d", "memory_experiential_weighting").length > 0, 10000);
await waitFor(() => false, 500);
const e11d = eventsOf("ew-g11d", "memory_experiential_weighting").at(-1)?.metadata;
if (viaOf(e11d, TENT)?.via !== "read" || viaOf(e11d, TENT)?.outcome !== "not_depended" || fm("ew-tent-pole.md").hits !== undefined || logLines().some((l) => l.memoryId === TENT)) bad.push("G21 aread the check finds not depended on doesn't count: " + JSON.stringify({ memories: e11d?.memories, hits: fm("ew-tent-pole.md").hits }));
// And a read it finds used and depended on counts, once.
await chat(`Read it.\nM-CALL mindstone_memory_read {"id":"${KAYAK_RACK}"}`, { conv: "ew-g11e" });
await waitFor(() => eventsOf("ew-g11e", "memory_experiential_weighting").length > 0, 10000);
const e11e = eventsOf("ew-g11e", "memory_experiential_weighting").at(-1)?.metadata;
if (viaOf(e11e, KAYAK_RACK)?.via !== "read" || viaOf(e11e, KAYAK_RACK)?.outcome !== "counted" || fm("ew-kayak-rack.md").hits !== "2") bad.push("G21 aread the check finds used counts: " + JSON.stringify({ memories: e11e?.memories, hits: fm("ew-kayak-rack.md").hits }));
// G21f. With the check switched off, the agent's search and read still leave their memory_tool_found event (the one
// onFound writes it on every turn; only the candidates wait for a turn the check could judge).
setConfig((c) => { c.memory.experientialWeighting = { enabled: false }; });
await chat(`Find it.\nM-CALL mindstone_memory_search {"query":"kayak rack straps"}`, { conv: "ew-g21f-search" });
await chat(`Read it.\nM-CALL mindstone_memory_read {"id":"${TENT}"}`, { conv: "ew-g21f-read" });
await waitFor(() => eventsOf("ew-g21f-search", "memory_tool_found").length > 0 && eventsOf("ew-g21f-read", "memory_tool_found").length > 0, 5000);
const f21s = eventsOf("ew-g21f-search", "memory_tool_found").at(-1)?.metadata;
const f21r = eventsOf("ew-g21f-read", "memory_tool_found").at(-1)?.metadata;
if (f21s?.tool !== "search" || !f21s.ids?.length || f21r?.tool !== "read" || !f21r.ids?.includes(TENT) || eventsOf("ew-g21f-search", "memory_experiential_weighting").length || eventsOf("ew-g21f-read", "memory_experiential_weighting").length) bad.push("G21f with the check off, search and read still write memory_tool_found (and no check runs): " + JSON.stringify({ search: f21s, read: f21r }));
setConfig((c) => { c.memory.autoRecall = true; delete c.memory.experientialWeighting; });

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

// G22. The switch's state rule over HTTP, through both surfaces that run the advanced-settings walk, for an admin
// without the permission. PATCH /admin/config/memory: from a malformed level, a write of a sibling key only moves the
// switch from off to the default and is refused (403, the file unchanged); the same write with enabled false, and a
// sibling write that leaves the switch as it was, are saved. PATCH /admin/agents/<id> (agents-write.ts; it writes
// nothing under memory, so it can't move the switch): with a malformed level in the file, an agent change is saved.
{
  const memoryBefore = readConfig().memory;
  const rows = [
    ["memory.experientialWeighting false, readCounts only", (c) => { c.memory.experientialWeighting = false; }, { experientialWeighting: { readCounts: true } }, 403],
    ['memory.experientialWeighting "off", readCounts only', (c) => { c.memory.experientialWeighting = "off"; }, { experientialWeighting: { readCounts: true } }, 403],
    ["memory.experientialWeighting [], agentFeedback only", (c) => { c.memory.experientialWeighting = []; }, { experientialWeighting: { agentFeedback: false } }, 403],
    ["memory false, autoRecall only", (c) => { c.memory = false; }, { autoRecall: false }, 403],
    ["memory null, autoRecall only", (c) => { c.memory = null; }, { autoRecall: false }, 403],
    ["memory.experientialWeighting false, readCounts with enabled false", (c) => { c.memory.experientialWeighting = false; }, { experientialWeighting: { readCounts: true, enabled: false } }, 200],
    ['enabled "off" (not a boolean), autoRecall only: the switch stays off', (c) => { c.memory.experientialWeighting = { enabled: "off" }; }, { autoRecall: false }, 200],
    ["enabled false, autoRecall only: the switch stays off", (c) => { c.memory.experientialWeighting = { enabled: false }; }, { autoRecall: false }, 200],
    ["the default (no experientialWeighting), readCounts and autoRecall: the switch stays the default", (c) => { delete c.memory.experientialWeighting; }, { autoRecall: false, experientialWeighting: { readCounts: true } }, 200],
    ["the default to off (enabled false): toward off is free", (c) => { delete c.memory.experientialWeighting; }, { experientialWeighting: { enabled: false } }, 200],
    ["on to off (enabled false): toward off is free", (c) => { c.memory.experientialWeighting = { enabled: true }; }, { experientialWeighting: { enabled: false } }, 200],
    ["off to on (enabled true): toward on needs the permission", (c) => { c.memory.experientialWeighting = { enabled: false }; }, { experientialWeighting: { enabled: true } }, 403],
  ];
  for (const [label, arrange, body, want] of rows) {
    setConfig((c) => { c.memory = { ...memoryBefore, autoRecall: true }; delete c.memory.experientialWeighting; arrange(c); });
    const fileBefore = JSON.stringify(readConfig().memory);
    const res = await patch(body);
    const unchanged = JSON.stringify(readConfig().memory) === fileBefore;
    if (res.status !== want || (want === 403 && !unchanged) || (want === 200 && unchanged)) bad.push(`G22 PATCH /admin/config/memory, ${label}: want ${want}: ` + JSON.stringify({ status: res.status, body: res.body, unchanged }));
  }
  setConfig((c) => { c.memory = { ...memoryBefore, experientialWeighting: false }; });
  const listed = await fetch(`${process.env.BASE}/admin/agents`, { headers: adminAs("admin-a") }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
  const agent = listed.body?.agents?.[0];
  const agentRes = agent ? await fetch(`${process.env.BASE}/admin/agents/${encodeURIComponent(agent.id)}`, { method: "PATCH", headers: { ...adminAs("admin-a"), "if-match": agent.etag }, body: JSON.stringify({ purpose: "Keeps the trail and gear notes in order." }) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) })) : undefined;
  if (!agent || agentRes?.status !== 200 || readConfig().memory?.experientialWeighting !== false) bad.push("G22 PATCH /admin/agents/<id> with a malformed level in the file: the agent change is saved, the level left as it was: " + JSON.stringify({ listed: listed.status, agent: agent?.id, res: agentRes }));
  setConfig((c) => { c.memory = memoryBefore; });
}

// G23. The config PATCH's order: validate (validateMindStoneConfig), then the walk. A malformed value written toward off
// over an absent section is refused by the config's check, 422 with code "invalid" and the check's words, the file
// unchanged: not saved (200) and not a permission refusal (403; the walk alone finds it free, toward off). A write that
// both fails the check and needs the permission gets the check's 422; the permission's 403 alone is the control.
// (`memory: false` can't be sent here: the route's body is the section, an object.)
{
  const memoryBefore = readConfig().memory;
  const rows = [
    ["memory.experientialWeighting false over an absent section", {}, { experientialWeighting: false }, 422, "invalid", "memory.experientialWeighting must be an object (or removed)"],
    ['memory.experientialWeighting "off" over an absent section', {}, { experientialWeighting: "off" }, 422, "invalid", "memory.experientialWeighting must be an object (or removed)"],
    ["an unlisted enabled and recallCheck on in one write: the check answers first", {}, { experientialWeighting: { enabled: "bogus" }, recallCheck: { enabled: true } }, 422, "invalid", 'memory.experientialWeighting.enabled must be true, false or "default" (or removed)'],
    ["recallCheck on alone (the control): the permission's refusal", {}, { recallCheck: { enabled: true } }, 403, "advanced", undefined],
  ];
  for (const [label, , body, wantStatus, wantCode, wantError] of rows) {
    setConfig((c) => { c.memory = { ...memoryBefore }; delete c.memory.experientialWeighting; delete c.memory.recallCheck; });
    const fileBefore = JSON.stringify(readConfig().memory);
    const res = await patch(body);
    const errors = (res.body?.errors ?? []).map((e) => e.error);
    const unchanged = JSON.stringify(readConfig().memory) === fileBefore;
    if (res.status !== wantStatus || res.body?.code !== wantCode || (wantError && !errors.includes(wantError)) || !unchanged) bad.push(`G23 PATCH /admin/config/memory, ${label}: want ${wantStatus} ${wantCode}: ` + JSON.stringify({ status: res.status, code: res.body?.code, errors, unchanged }));
  }
  setConfig((c) => { c.memory = memoryBefore; });
}

// G24. The count script and the packet over this smoke's own gateway data dir (memory.vectorStore "memory", no recall
// index): the injected chunks' text, rebuilt from the memory files, verifies against the gateway's own recall hashes.
{
  const { spawnSync } = await import("node:child_process");
  const dataDir = paths.dataDir;
  const out24 = fs.mkdtempSync(path.join(process.env.TMPDIR || path.dirname(root), "ew-g24-"));
  const report24 = spawnSync(process.execPath, ["scripts/report-use-check-trial.mjs", "--data", dataDir, "--from", "2020-01-01T00:00:00Z", "--to", "2100-01-01T00:00:00Z", "--gateway-log", path.join(root, "gateway.log"), "--sample", "40", "--seed", "11"], { encoding: "utf8" });
  const sampleRows = report24.stdout.split("\n").filter((l) => l.startsWith("sample-")).map((l) => JSON.parse(l.slice(l.indexOf("{"))));
  const list24 = path.join(out24, "list.jsonl");
  fs.writeFileSync(list24, sampleRows.map((r) => JSON.stringify(r)).join("\n") + "\n");
  const packetDir = path.join(out24, "packet");
  const packet24 = spawnSync(process.execPath, ["scripts/use-check-label-packet.mjs", "--data", dataDir, "--list", list24, "--out", packetDir], { encoding: "utf8" });
  const rows24 = fs.existsSync(packetDir) ? fs.readdirSync(packetDir).map((f) => JSON.parse(fs.readFileSync(path.join(packetDir, f), "utf8"))) : [];
  const tally = {};
  for (const r of rows24) for (const s of r.shown) {
    const k = (tally[s.via] ??= { shown: 0, verified: 0, withText: 0 });
    k.shown += 1;
    if (s.verified === true) k.verified += 1;
    if (typeof s.text === "string") k.withText += 1;
  }
  const unlabelableLine = packet24.stdout.split("\n").find((l) => l.startsWith("unlabelable ")) ?? "";
  console.log(`G24 packet over the gateway's data dir: rows ${rows24.length}; by way shown ${JSON.stringify(tally)}; ${unlabelableLine.split(" ").slice(0, 2).join(" ")}`);
  if (![0, 1, 4].includes(report24.status) || !sampleRows.length || packet24.status !== 0 || !(tally.recall?.verified > 0) || rows24.length !== sampleRows.length) bad.push("G24 the packet over the gateway's own data dir verifies injected chunks: " + JSON.stringify({ report: report24.status, reportErr: report24.stderr.slice(0, 300), samples: sampleRows.length, packet: packet24.status, packetErr: packet24.stderr.slice(0, 300), tally }));
  fs.rmSync(out24, { recursive: true, force: true });
}

// G25. The run journal on the real gateway (gateway/runs.jsonl): its first record is a start, written before the
// gateway took a turn (before the first transcript entry), every record a start or a close, and each start carries
// the host's boot time (Linux and macOS) and its in-flight list.
{
  const journalFile = path.join(paths.dataDir, "gateway", "runs.jsonl");
  const recs = fs.existsSync(journalFile) ? fs.readFileSync(journalFile, "utf8").split("\n").filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return { unparsed: l }; } }) : [];
  const starts = recs.filter((r) => Number.isFinite(r.start));
  const tdir = path.join(paths.dataDir, "transcripts");
  const times = fs.existsSync(tdir) ? fs.readdirSync(tdir).filter((f) => f.endsWith(".jsonl")).flatMap((f) => fs.readFileSync(path.join(tdir, f), "utf8").split("\n").filter(Boolean).map((l) => { try { return Date.parse(JSON.parse(l).timestamp); } catch { return NaN; } })).filter(Number.isFinite) : [];
  const firstEntry = times.length ? Math.min(...times) : NaN;
  const bootOk = (r) => (["linux", "darwin"].includes(process.platform) ? Number.isFinite(r.hostBootAt) && r.hostBootAt > 0 && r.hostBootAt <= r.start : r.hostBootAt === null);
  console.log(`G25 run journal: records ${recs.length}; starts ${starts.length}; first start ${starts[0] ? new Date(starts[0].start).toISOString() : "none"}; first transcript entry ${Number.isFinite(firstEntry) ? new Date(firstEntry).toISOString() : "none"}; hostBootAt ${starts[0]?.hostBootAt ?? "none"}`);
  if (!starts.length || recs[0] !== starts[0] || !(starts[0].start < firstEntry) || recs.some((r) => !Number.isFinite(r.start) && !Number.isFinite(r.close)) || starts.some((r) => !Number.isInteger(r.pid) || !Array.isArray(r.inflightAtPriorEnd) || !bootOk(r))) bad.push("G25 the gateway's run journal starts with a start record written before its first turn, with the host's boot time: " + JSON.stringify({ recs: recs.slice(0, 5), firstEntry }));
}

const rejected = records().filter((r) => r.rejected);
if (rejected.length) bad.push("the stub refused requests: " + JSON.stringify(rejected));
if (bad.length) { bad.printed = true; console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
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
