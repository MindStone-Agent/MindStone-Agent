#!/usr/bin/env node
// The use check's trial counts (#199 part 1): read-only, from one install's data dir, for a time window.
//
//   node scripts/report-use-check-trial.mjs --data <dataDir> --from <iso> --to <iso> --gateway-log <file>
//        [--operator-notes <file>] [--sample 30] [--seed <n>] [--transcripts <dir>]
//
// --from and --to carry a time zone (Z or an offset); the window is [from, to). --seed is an integer, 0 to 2^32 - 1.
// --transcripts defaults to <dataDir>/transcripts (set it when MINDSTONE_AGENT_TRANSCRIPT_DIR points elsewhere).
// --gateway-log is the gateway's log for the window: only it holds a hit, an event or a found event that couldn't be
// written, and a read not counted; without it the report prints "bar 4 unverified" and exits 3. The log is evidence
// only: what ended a run is read from the run journal, never from the log's text. --operator-notes defaults to
// <dataDir>/gateway/operator-notes.jsonl (absent there: no notes, and the report says so; a path given and absent is
// an input error): one JSON line per stop, kill or reboot, written before it, { "at": "<iso with zone>", "by":
// "<name>", "action": "stop" | "kill" | "reboot" }.
//
// Exit codes: 0 the report, nothing failing; 1 a failing count (bar 1: a use-check hit NOT-SHOWN, or not counted on
// its own turn's event; a due turn with more than one terminal event; a NO-EVENT turn counted against bar 4; a STOP
// line); 2 an input error, with no report (a usage error, a file or folder not found, a line that isn't JSON, a
// transcript that isn't a regular file: named on stderr); 3 the report, nothing failing, bar 4 unverified (no
// --gateway-log); 4 the report is incomplete, nothing failing: due turns still queued (pending, below), so rerun it
// when the gateway's use-check queue is idle.
//
// NO-EVENT turns and unclean ends (PM ruling, structural): a clean close ends each live job's turn with
// skipped_shutdown, so a due turn with no terminal event (NO-EVENT) comes from an unclean end. What ended the run is
// read from the gateway's run journal, <dataDir>/gateway/runs.jsonl (gateway run-journal.ts; append-only, never
// trimmed, every record read): a start record, written and flushed before the gateway accepts a turn, { "start": <ms>,
// "pid", "hostBootAt": <ms> | null, "inflightAtPriorEnd": [turnKey, ...] } (the use-check jobs whose in-flight marker
// the last run left, read before the markers are cleared), and a close record at the end of a clean close, after the
// skipped_shutdown events, { "close": <ms>, "pid" }.
//   - Pending, not NO-EVENT: a due turn with no terminal event and no journal record after its reply, while the
//     gateway is up (the journal's last record is a start) and the reply is recent (less than 30 minutes before the
//     report runs: past one job's longest run, 12 requests of 60 s, with room for a short queue). Its check may still
//     be queued. It is left out of bar 4 and the storm, listed on its own "pending:" line (ids only), and the report
//     exits 4.
//   - Its unclean end: the first start record after the turn's reply, with no close record between the reply and it.
//     A NO-EVENT with no start after it (and not pending) is unexplained; one with a close record first (the run
//     closed cleanly and still wrote no event) is unknown, with that close's time.
//   - Each NO-EVENT turn's class at its unclean end, in this order:
//       crash_use_check  the start's inflightAtPriorEnd isn't empty (a use-check job was mid-flight when the run
//                        ended): against bar 4, and the report prints "STOP: a crash in the use-check path" (the
//                        trial's immediate stop);
//       host_reboot      the start's hostBootAt (the host's OS boot time) is after the turn's reply: EXCUSED;
//       operator         an operator note with its time after the turn's reply and no later than the start: EXCUSED
//                        (no time cap; a note after the start excuses nothing);
//       unknown          none of these: against bar 4.
//   - An unexplained NO-EVENT counts against bar 4. More than 3 NO-EVENT turns (any class) with replies inside any
//     rolling hour prints "STOP: NO-EVENT storm".
//
// Reads, and writes nothing:
//   <dataDir>/logs/recall-usage.jsonl   one line per ranked recall candidate (core memory/recall-usage.ts)
//   <dataDir>/logs/memory-weights.jsonl one line per weight change (core memory/experiential-weights.ts, appendLog)
//   <transcripts>/*.jsonl               each conversation's entries: the turn's recall and memory-tool events, its
//                                       reply, and the use check's own event (a .jsonl that isn't a regular file, a
//                                       symbolic link say, is refused: exit 2; other entries are listed as skipped)
//   <dataDir>/gateway/runs.jsonl        the gateway's run journal (absent: no start is known, and the report says so)
//   the operator notes                  --operator-notes, else <dataDir>/gateway/operator-notes.jsonl
// Prints counts and ids only: no chat, memory, query or reply text (the recall log's `query` is not read). Ids can
// still carry the owner's words or identifiers: an owner's memory file is named by its path (memory:memory/<name>.md),
// and a transcript chunk's id holds its session key, base64url-encoded (the Console user and conversation, or a
// connector's sender). A labeler's brief and the report treat every id as the owner's text. It reads the default
// agent's data dir; a User agent's store (<dataDir>/agents/<id>/) is out of its reach.
//
// The denominator: a turn is due a use check by the gateway's one definition (useCheckDue, gateway
// experiential-weighting.ts), which marks the reply (`useCheckDue` on the assistant entry). Every due turn ends in
// exactly one terminal event (`terminal`: checked, skipped with `skipReason`, or error with `errorClass`); coverage
// counts from those events, and a due turn with none, or with two, fails.
//
// Windowing: turns by their reply's time (a run's assistant entry). Bar 1 joins every use-check hit in the weight log,
// whatever its time: a hit is written after its turn's reply, so a turn inside the window can have its hit after --to
// (the check was off before the deploy, so there are none earlier). EW2, the hit sample and the hits by source count a
// line on a turn by that turn's reply time, and a line with no turn by its own time.
//
// The join (a turn is a run id):
//   - the use check's hit names the reply's entry id (`turnId`, gateway experiential-weighting.ts, recordAutomaticUse
//     and the event's turnId), and the reply's entry carries the run id (gateway index.ts, the assistant entry);
//   - a memory read's and memory_feedback's lines name the owner's message's entry id; a user entry carries no run id
//     (core transcript/store.ts, createTranscriptEntry), so it belongs to the run of the next entry in the same
//     conversation that has one, the use check's own (late) event excepted;
//   - the turn's shown set, documents and chunks apart: the documents and chunks on its `memory_recall_injected` event
//     (gateway index.ts), the chunks a memory search showed and the documents a memory read opened (`memory_tool_found`,
//     from #879 on). A hit is shown when its memory is a shown document, its chunk a shown chunk, or a shown chunk's
//     document (a chunk id is its document's id and "#<ordinal>", core sqlite-memory.ts); a document's own id is never
//     cut, so a document id ending in "#<digits>" names only itself;
//   - each use-check hit is also checked against its own turn's event: the event lists the memory as `counted`.
//
// The shown sample is drawn from weightable memories (core's resolveWeightableMemories, against the install's files
// and recall index, read only) shown on turns the check was due on; those left out are counted by why (not_weightable,
// turn_not_due). It reads the built core (npm run build:mindstone first).
//
// Sample rows are one JSON object each after "sample-hit <n> " or "sample-shown <n> " (and NOT-SHOWN rows after
// "NOT-SHOWN "), every character past ASCII escaped (\uXXXX), so `JSON.parse(line.slice(line.indexOf("{")))` gives the
// ids back exactly: sample (hit or shown), memoryId, turnId, runId, via (recall, search, read: every way the turn showed
// the memory), chunkIds, recallSha256 (the injected chunks' hashes, from the recall event) and searchPositions (for
// each search that showed it: the found event's ordinal in the turn and the chunk's place in its ids, from 1). Ids and
// hashes only.
import { lstatSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";

const USAGE = "usage: node scripts/report-use-check-trial.mjs --data <dataDir> --from <iso with zone> --to <iso with zone> --gateway-log <file> [--operator-notes <file>] [--sample 30] [--seed <0..2^32-1>] [--transcripts <dir>]";
const fail = (message) => {
  console.error(message);
  process.exit(2);
};

// --- Arguments: known flags only, each with a value that isn't another flag. ---
const FLAGS = new Set(["data", "from", "to", "sample", "seed", "gateway-log", "transcripts", "operator-notes"]);
const given = new Map();
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i += 2) {
  const flag = argv[i];
  const value = argv[i + 1];
  if (!flag.startsWith("--") || !FLAGS.has(flag.slice(2))) fail(`unknown argument: ${flag}\n${USAGE}`);
  if (value === undefined || value.startsWith("--")) fail(`${flag} needs a value\n${USAGE}`);
  if (given.has(flag.slice(2))) fail(`${flag} given twice\n${USAGE}`);
  given.set(flag.slice(2), value);
}
const arg = (name, fallback) => given.get(name) ?? fallback;
const ZONED = /(?:Z|[+-]\d{2}:\d{2})$/;
const timeArg = (name) => {
  const text = arg(name);
  if (!text || !ZONED.test(text) || !Number.isFinite(Date.parse(text))) fail(`--${name} must be a time with its zone (Z or +hh:mm)\n${USAGE}`);
  return Date.parse(text);
};
const data = arg("data");
if (!data) fail(USAGE);
const from = timeArg("from");
const to = timeArg("to");
if (!(to > from)) fail(`--to must be after --from\n${USAGE}`);
const sampleSize = Number(arg("sample", "30"));
const seed = Number(arg("seed", "1"));
if (!Number.isInteger(sampleSize) || sampleSize < 0) fail(`--sample must be a whole number\n${USAGE}`);
if (!Number.isInteger(seed) || seed < 0 || seed >= 2 ** 32) fail(`--seed must be a whole number from 0 to 2^32 - 1\n${USAGE}`);
const gatewayLog = arg("gateway-log");
const transcriptDir = arg("transcripts", join(data, "transcripts"));
const inWindow = (ts) => {
  const t = Date.parse(ts ?? "");
  return Number.isFinite(t) && t >= from && t < to;
};

// --- The inputs: each must be there, and every line must be JSON (a cut or broken line fails closed). ---
const kindOf = (path) => {
  try {
    const stat = lstatSync(path);
    return stat.isSymbolicLink() ? "link" : stat.isFile() ? "file" : stat.isDirectory() ? "dir" : "other";
  } catch {
    return "missing";
  }
};
const weightsFile = join(data, "logs", "memory-weights.jsonl");
const recallFile = join(data, "logs", "recall-usage.jsonl");
const runsFile = join(data, "gateway", "runs.jsonl");
const operatorNotesFile = arg("operator-notes", join(data, "gateway", "operator-notes.jsonl"));
const missing = [];
if (kindOf(data) !== "dir") missing.push(`${data} (the data dir)`);
if (kindOf(weightsFile) !== "file") missing.push(weightsFile);
if (kindOf(recallFile) !== "file") missing.push(recallFile);
if (kindOf(transcriptDir) !== "dir") missing.push(`${transcriptDir} (the transcripts folder)`);
if (gatewayLog !== undefined && kindOf(gatewayLog) !== "file") missing.push(`${gatewayLog} (the gateway log)`);
if (given.has("operator-notes") && kindOf(operatorNotesFile) !== "file") missing.push(`${operatorNotesFile} (the operator notes)`);
if (missing.length) fail(`not found: ${missing.join("; ")}`);
// The run journal and the default notes file may be absent, but what is there must be a regular file.
for (const file of [runsFile, operatorNotesFile]) if (!["file", "missing"].includes(kindOf(file))) fail(`refused: ${file} isn't a regular file`);
// A transcript that isn't a regular file (a symbolic link, say) would be read as nothing: refused, named.
const transcriptListing = readdirSync(transcriptDir).sort();
const notRegular = transcriptListing.filter((f) => f.endsWith(".jsonl") && kindOf(join(transcriptDir, f)) !== "file");
if (notRegular.length) fail(`refused: transcripts that aren't regular files: ${notRegular.join(", ")}`);
const skippedEntries = transcriptListing.filter((f) => !f.endsWith(".jsonl"));
// The built core (npm run build:mindstone): which shown memories are weightable. The install's default layout under
// --data, and its config.json when there is one; the environment's MINDSTONE_AGENT_*_DIR overrides aren't applied.
const core = await import(new URL("../packages/mindstone-core/dist/index.js", import.meta.url));
const installPaths = core.runtimePathsFromEnv({ MINDSTONE_AGENT_DATA_DIR: data, MINDSTONE_AGENT_RUNTIME_DIR: dirname(data), MINDSTONE_AGENT_ROOT: dirname(dirname(data)) });
let installConfig;
if (kindOf(join(data, "config.json")) === "file") {
  try {
    installConfig = JSON.parse(readFileSync(join(data, "config.json"), "utf8"));
  } catch {
    fail(`unreadable: ${join(data, "config.json")} isn't JSON; nothing is reported`);
  }
}
const filesRead = [];
const jsonl = (file) => {
  const out = [];
  let n = 0;
  for (const [index, line] of readFileSync(file, "utf8").split("\n").entries()) {
    if (!line.trim()) continue;
    n += 1;
    try {
      out.push(JSON.parse(line));
    } catch {
      fail(`unreadable: ${file} line ${index + 1} isn't JSON (a cut or broken line); nothing is reported`);
    }
  }
  filesRead.push([file, n]);
  return out;
};

// --- The transcripts: runs, their shown sets, the reply's entry id, and the use check's events. ---
const runs = new Map();
const runOf = (runId, sessionKey) => {
  let run = runs.get(runId);
  if (!run) {
    run = { runId, sessionKey, docIds: new Set(), chunkIds: new Set(), recallHash: new Map(), recallDocs: new Set(), searches: [], readIds: new Set(), tools: { search: 0, read: 0 }, feedbackIds: new Set(), assistantId: undefined, assistantTs: undefined, due: false, checks: [] };
    runs.set(runId, run);
  }
  return run;
};
const runOfReply = new Map();
const runOfMessage = new Map();
let toolEvents = 0;
const transcriptFiles = transcriptListing.filter((f) => f.endsWith(".jsonl"));
for (const file of transcriptFiles) {
  const waiting = [];
  for (const entry of jsonl(join(transcriptDir, file))) {
    if (entry?.role === "user" && typeof entry.id === "string") waiting.push(entry.id);
    if (typeof entry?.runId !== "string") continue;
    const meta = entry.metadata ?? {};
    // The use check's event is written after the reply and can land after the owner's next message: it doesn't take
    // that message into its run.
    if (meta.event !== "memory_experiential_weighting") for (const id of waiting.splice(0)) runOfMessage.set(id, entry.runId);
    const run = runOf(entry.runId, file);
    if (entry.role === "assistant" && typeof entry.id === "string") {
      run.assistantId = entry.id;
      run.assistantTs = entry.timestamp;
      // Due a use check: the gateway's one definition (useCheckDue, gateway experiential-weighting.ts), marked on the reply.
      run.due = meta.useCheckDue === true;
      runOfReply.set(entry.id, entry.runId);
    }
    if (meta.event === "memory_recall_injected" && Array.isArray(meta.hits)) {
      for (const hit of meta.hits) {
        if (typeof hit?.id === "string") {
          run.docIds.add(hit.id);
          run.recallDocs.add(hit.id);
        }
        if (typeof hit?.chunkId === "string") {
          run.chunkIds.add(hit.chunkId);
          if (typeof hit.sha256 === "string") run.recallHash.set(hit.chunkId, hit.sha256);
          else run.recallHash.set(hit.chunkId, undefined);
        }
      }
    }
    if (meta.event === "memory_tool_found" && Array.isArray(meta.ids)) {
      toolEvents += 1;
      const tool = meta.tool === "read" ? "read" : "search";
      const ids = meta.ids.filter((id) => typeof id === "string");
      if (tool === "search") run.searches.push(ids);
      for (const id of ids) {
        run.tools[tool] += 1;
        // A search's ids are chunk ids; a read's is the document's id.
        if (tool === "read") {
          run.docIds.add(id);
          run.readIds.add(id);
        } else run.chunkIds.add(id);
      }
    }
    if (meta.event === "agent_memory_feedback" && typeof meta.memoryId === "string") run.feedbackIds.add(meta.memoryId);
    if (meta.event === "memory_experiential_weighting") run.checks.push({ ts: entry.timestamp, meta });
  }
}
// A chunk's id is its document's id and "#<ordinal>" (core sqlite-memory.ts); only that suffix is cut, and only from a
// chunk id, so a "#" in a file's own name stays and a document id is matched whole.
const base = (id) => String(id).replace(/#\d+$/, "");
const shownIn = (run, memoryId, chunkId) => {
  if (!run) return false;
  if (run.docIds.has(memoryId) || (chunkId && run.chunkIds.has(chunkId))) return true;
  for (const id of run.chunkIds) if (base(id) === memoryId) return true;
  return false;
};
const windowRuns = [...runs.values()].filter((run) => inWindow(run.assistantTs));
// How a run showed a memory: every way, its chunks, the injected chunks' hashes and each search's place.
const howShown = (run, memoryId) => {
  const via = [];
  const chunkIds = [...run.chunkIds].filter((id) => base(id) === memoryId || id === memoryId).sort(byText);
  const injectedChunks = [...run.recallHash.keys()].filter((id) => base(id) === memoryId);
  if (run.recallDocs.has(memoryId) || injectedChunks.length) via.push("recall");
  const searchPositions = [];
  run.searches.forEach((ids, n) => ids.forEach((id, i) => { if (base(id) === memoryId || id === memoryId) searchPositions.push({ search: n + 1, position: i + 1 }); }));
  if (searchPositions.length) via.push("search");
  if (run.readIds.has(memoryId)) via.push("read");
  const recallSha256 = injectedChunks.sort(byText).map((id) => run.recallHash.get(id)).filter((h) => typeof h === "string");
  return { via, chunkIds, recallSha256, searchPositions };
};

// --- The recall-usage log: auto-recall turns and what they injected. ---
const recall = jsonl(recallFile).filter((row) => row?.path === "auto" && inWindow(row.ts));
const recallTurns = new Map();
for (const row of recall) {
  const turn = recallTurns.get(row.ts) ?? { injected: 0 };
  if (row.injected === true) turn.injected += 1;
  recallTurns.set(row.ts, turn);
}
const injectedRows = recall.filter((row) => row.injected === true);

// --- The weight log: hits by source and reason; the use check's hits. Exact duplicate lines count once. ---
const allWeights = [];
let duplicateLines = 0;
{
  const seen = new Set();
  for (const line of jsonl(weightsFile)) {
    const key = JSON.stringify(line);
    if (seen.has(key)) {
      duplicateLines += 1;
      continue;
    }
    seen.add(key);
    allWeights.push(line);
  }
}
// A line's turn: the run its turnId names (a reply's id, or an owner message's); its time for the window is that
// turn's reply time, and its own time when it names no turn this install's transcripts hold.
const runOfLine = (line) => runs.get(runOfReply.get(line?.turnId) ?? runOfMessage.get(line?.turnId) ?? "");
const lineInWindow = (line) => {
  const run = runOfLine(line);
  return run?.assistantTs ? inWindow(run.assistantTs) : inWindow(line?.ts);
};
const isUseHit = (line) => (line?.changes?.hits?.delta ?? 0) > 0 && line.source === "auto" && line.reason === "decision_used_and_depended";
const weights = allWeights.filter(lineInWindow);
const hitLines = weights.filter((line) => (line.changes?.hits?.delta ?? 0) > 0);
const bySource = new Map();
for (const line of hitLines) {
  const key = `${line.source ?? "?"}/${line.reason ?? "-"}`;
  bySource.set(key, (bySource.get(key) ?? 0) + 1);
}
// Bar 1 joins every use-check hit in the log, whatever its time (see the header).
const barOneHits = allWeights.filter(isUseHit);
const readLines = allWeights.filter((line) => line.source === "auto" && line.reason === "memory_read");
const agentLines = allWeights.filter((line) => line.source === "agent");
const sameRunMessage = (lines, memoryId, runId) => lines.some((line) => line.memoryId === memoryId && runOfMessage.get(line.turnId) === runId);

const out = [];
const p = (line) => out.push(line);
// One JSON object, every character past ASCII escaped, so the ids parse back exactly and print as they are.
const json = (value) => JSON.stringify(value).replace(/[^\x00-\x7e]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`);
p(`use check trial report: window ${new Date(from).toISOString()} to ${new Date(to).toISOString()} (turns by their reply's time)`);
p("note: ids can carry the owner's words or identifiers (memory:memory/<name>.md, a transcript chunk's session key): treat them as the owner's text");
p(`turns: auto-recall ${recallTurns.size}; with an injected memory ${[...recallTurns.values()].filter((t) => t.injected > 0).length}; replies in the transcripts ${windowRuns.filter((r) => r.assistantId).length}`);
p(`injected: lines ${injectedRows.length}; distinct memories ${new Set(injectedRows.map((row) => base(row.chunk_id ?? row.source_path))).size}`);
p(`shown by the memory tools: search ${windowRuns.reduce((n, r) => n + r.tools.search, 0)}; read ${windowRuns.reduce((n, r) => n + r.tools.read, 0)}${toolEvents ? "" : " (no memory_tool_found event in the transcripts: search and read shown sets aren't recorded before #879)"}`);
for (const [key, n] of [...bySource].sort()) p(`hits: ${key} ${n}`);

// Pass-bar item 1: every use-check hit joined to its turn's shown set, and listed as counted on that turn's event.
let failing = 0;
const joined = barOneHits.map((line) => {
  const runId = runOfReply.get(line.turnId);
  const run = runId ? runs.get(runId) : undefined;
  const shown = shownIn(run, line.memoryId, line.chunkId);
  const counted = Boolean(run?.checks.some((c) => Array.isArray(c.meta.memories) && c.meta.memories.some((entry) => entry?.memoryId === line.memoryId && entry.outcome === "counted")));
  return { line, runId, run, shown, counted };
});
const notShown = joined.filter((j) => !j.shown);
const notCounted = joined.filter((j) => j.shown && !j.counted);
const inWindowHits = joined.filter((j) => (j.run?.assistantTs ? inWindow(j.run.assistantTs) : inWindow(j.line.ts)));
failing += notShown.length + notCounted.length;
p(`use-check hits: in the window ${inWindowHits.length}; in the log (bar 1) ${joined.length}; joined to a shown set ${joined.length - notShown.length}; NOT-SHOWN ${notShown.length}; shown but not counted on their turn's event ${notCounted.length}`);
for (const j of notShown) p(`NOT-SHOWN ${json({ memoryId: j.line.memoryId, turnId: j.line.turnId ?? null, runId: j.runId ?? null, ...(j.run ? { shownDocuments: j.run.docIds.size, shownChunks: j.run.chunkIds.size } : { note: "no reply entry with that id" }) })}`);
for (const j of notCounted) p(`NOT-COUNTED-ON-EVENT ${json({ memoryId: j.line.memoryId, turnId: j.line.turnId ?? null, runId: j.runId ?? null })}`);

// EW2: distinct shown memories that gained a use-check hit on a turn (in the window) with no memory read and no
// memory_feedback for them.
const ew2 = new Set();
for (const j of inWindowHits) {
  if (!j.shown || !j.run) continue;
  const { memoryId } = j.line;
  if (sameRunMessage(readLines, memoryId, j.runId) || j.run.readIds.has(memoryId)) continue;
  if (sameRunMessage(agentLines, memoryId, j.runId) || j.run.feedbackIds.has(memoryId)) continue;
  ew2.add(memoryId);
}
p(`EW2: ${ew2.size} distinct memories`);

// Health, from the use check's own events, and the gateway's log for what no event records.
const checks = windowRuns.flatMap((run) => run.checks.map((c) => ({ ...c, run })));
const outcomes = new Map();
for (const c of checks) outcomes.set(c.meta.outcome, (outcomes.get(c.meta.outcome) ?? 0) + 1);
const sum = (f) => checks.reduce((n, c) => n + (Number(f(c.meta)) || 0), 0);
const pct = (values, q) => {
  if (!values.length) return "n/a";
  const sorted = [...values].sort((a, b) => a - b);
  return String(sorted[Math.min(sorted.length - 1, Math.ceil(q * sorted.length) - 1)]);
};
const checked = checks.filter((c) => c.meta.outcome === "checked");
const own = checked.map((c) => c.meta.durationMs).filter((v) => typeof v === "number");
const perRequest = checked.filter((c) => typeof c.meta.durationMs === "number" && Number(c.meta.requests) > 0).map((c) => Math.round(c.meta.durationMs / c.meta.requests));
const after = checked.map((c) => Date.parse(c.ts) - Date.parse(c.run.assistantTs)).filter((v) => Number.isFinite(v));
let maxInFlight = 0;
const byConversation = new Map();
for (const c of checked) {
  const list = byConversation.get(c.run.sessionKey) ?? [];
  list.push([Date.parse(c.run.assistantTs), Date.parse(c.ts)]);
  byConversation.set(c.run.sessionKey, list);
}
for (const intervals of byConversation.values()) {
  for (const [start] of intervals) maxInFlight = Math.max(maxInFlight, intervals.filter(([s, e]) => s <= start && start < e).length);
}
p(`health: events ${checks.length} (${[...outcomes].sort().map(([k, n]) => `${k} ${n}`).join(", ") || "none"}); requests answered ${sum((m) => m.requests)}; errors ${sum((m) => m.counts?.errors)}; timeouts ${sum((m) => m.counts?.timeouts)}`);
// The denominator: every turn the check was due on (the reply's useCheckDue mark), and its one terminal event:
// checked, skipped with its reason, or error. A turn replaced by a newer one of its conversation (skipped_superseded)
// or dropped at the queue's cap (skipped_queue) was not checked: both count here, beside the requests that timed out.
// Both fail closed (no hit); a replaced turn's reads count as reads, and a dropped turn's reads are not counted. A due
// turn with no terminal event (no_event) or with more than one (doubled) is a failing count. An event on a turn not
// marked due (a turn from before the mark) is shown, not failed.
const outcomeCount = (outcome) => outcomes.get(outcome) ?? 0;
const queueDropped = outcomeCount("skipped_queue");
const replaced = outcomeCount("skipped_superseded");
const terminalOf = (meta) => meta.terminal ?? (meta.outcome === "checked" ? "checked" : String(meta.outcome).startsWith("skipped_") ? "skipped" : "error");
const dueRuns = windowRuns.filter((run) => run.due);
const noEvent = dueRuns.filter((run) => run.checks.length === 0);
const doubled = dueRuns.filter((run) => run.checks.length > 1);
const unmarked = windowRuns.filter((run) => !run.due && run.checks.length > 0);
// NO-EVENT turns are judged below, by their unclean end (the PM's ruling); a doubled turn always fails.
failing += doubled.length;
const dueChecks = dueRuns.flatMap((run) => run.checks);
const skipReasons = new Map();
for (const c of dueChecks) if (terminalOf(c.meta) === "skipped") {
  const reason = c.meta.skipReason ?? String(c.meta.outcome).slice("skipped_".length);
  skipReasons.set(reason, (skipReasons.get(reason) ?? 0) + 1);
}
p(`coverage: turns due ${dueRuns.length}: checked ${dueChecks.filter((c) => terminalOf(c.meta) === "checked").length}; skipped ${dueChecks.filter((c) => terminalOf(c.meta) === "skipped").length} (${[...skipReasons].sort().map(([k, n]) => `${k} ${n}`).join(", ") || "none"}); error ${dueChecks.filter((c) => terminalOf(c.meta) === "error").length}; replaced by a newer turn (skipped_superseded) ${replaced}; dropped at the queue cap (skipped_queue) ${queueDropped}; requests timed out ${sum((m) => m.counts?.timeouts)}; no_event ${noEvent.length} (due, no terminal event); doubled ${doubled.length}; events on turns not marked due ${unmarked.length}`);
for (const run of doubled) p(`DOUBLED ${json({ runId: run.runId, turnId: run.assistantId, events: run.checks.length })}`);
p(`health: max checks pending per conversation ${maxInFlight} (from reply to the check's event)`);
p(`health: per check, ms p50 ${pct(own, 0.5)} p95 ${pct(own, 0.95)}; per answered request (a check's time over its requests), ms p50 ${pct(perRequest, 0.5)} p95 ${pct(perRequest, 0.95)}; reply to event, ms p50 ${pct(after, 0.5)} p95 ${pct(after, 0.95)}`);
// The gateway log: what no event records (a hit, an event or a found event that couldn't be written, a read not
// counted; a job that threw also writes its error event). Its lines are counted in the window by their own time when
// they carry one; lines with no time can't be windowed, and the report says so.
const GATEWAY_FAILURES = /the automatic use check failed|a use the decision model found could not be recorded|the use check could not be recorded|recording what a memory (?:search|read) found failed|a memory read was not counted as a use/;
let barFourUnverified = false;
const gatewayLines = gatewayLog !== undefined ? readFileSync(gatewayLog, "utf8").split("\n") : [];
if (gatewayLog !== undefined) {
  const lines = gatewayLines.filter((l) => l.trim());
  filesRead.push([gatewayLog, lines.length]);
  const timeOf = (l) => {
    const m = /^\[?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))/.exec(l);
    return m ? m[1] : undefined;
  };
  const failures = lines.filter((l) => GATEWAY_FAILURES.test(l));
  const timed = failures.filter((l) => timeOf(l) !== undefined);
  const untimed = failures.length - timed.length;
  const inside = timed.filter((l) => inWindow(timeOf(l))).length;
  p(`health: gateway log failure lines ${inside + untimed} (${inside} in the window by their own time; ${untimed} with no time, counted from the whole file)`);
} else {
  barFourUnverified = true;
  p("health: bar 4 unverified: no --gateway-log (only the gateway log holds a hit, event or found event that couldn't be written, and a read not counted; the counts above come from the check's own events)");
}

// --- NO-EVENT turns and their unclean ends (the PM's structural ruling; the rules are in the header). ---
// The run journal, every record (it is never trimmed), in time order: a record that is neither a start nor a close
// fails closed.
const journal = [];
let journalNote = "";
if (kindOf(runsFile) === "file") {
  for (const [i, rec] of jsonl(runsFile).entries()) {
    const pidOk = Number.isInteger(rec?.pid);
    if (rec && Number.isFinite(rec.start) && pidOk && (rec.hostBootAt === null || Number.isFinite(rec.hostBootAt)) && Array.isArray(rec.inflightAtPriorEnd) && rec.inflightAtPriorEnd.every((k) => typeof k === "string")) journal.push({ kind: "start", at: rec.start, hostBootAt: rec.hostBootAt, inflightAtPriorEnd: rec.inflightAtPriorEnd });
    else if (rec && Number.isFinite(rec.close) && pidOk) journal.push({ kind: "close", at: rec.close });
    else fail(`unreadable: ${runsFile} record ${i + 1} isn't a start or a close record; nothing is reported`);
  }
  journal.sort((a, b) => a.at - b.at);
} else {
  journalNote = " (no gateway/runs.jsonl: no start is known)";
}
// The operator notes: what the operator stopped, killed or rebooted, and when.
const notes = [];
let notesNote = "";
if (kindOf(operatorNotesFile) === "file") {
  for (const [i, note] of jsonl(operatorNotesFile).entries()) {
    if (!note || typeof note.at !== "string" || !ZONED.test(note.at) || !Number.isFinite(Date.parse(note.at)) || typeof note.by !== "string" || !note.by.trim() || !["stop", "kill", "reboot"].includes(note.action)) fail(`unreadable: ${operatorNotesFile} note ${i + 1} isn't { "at": "<iso with zone>", "by": "<name>", "action": "stop" | "kill" | "reboot" }; nothing is reported`);
    notes.push({ at: Date.parse(note.at), action: note.action });
  }
} else {
  notesNote = " (no operator notes file: no note is known)";
}
// A NO-EVENT turn's class at its unclean end, in the ruled order.
const causeOf = (start, reply) => {
  if (start.inflightAtPriorEnd.length > 0) return "crash_use_check";
  if (start.hostBootAt !== null && start.hostBootAt > reply) return "host_reboot";
  if (notes.some((n) => n.at > reply && n.at <= start.at)) return "operator";
  return "unknown";
};
const EXCUSED = new Set(["host_reboot", "operator"]);
// Pending: the gateway is still up (the journal's last record is a start) and the reply is recent, so the turn's check
// may still be queued (one job runs at a time, up to 12 requests of 60 s each).
const PENDING_MS = 30 * 60_000;
const gatewayUp = journal.at(-1)?.kind === "start";
const reportAt = Date.now();
const classified = noEvent.map((run) => {
  const reply = Date.parse(run.assistantTs);
  // What ended the reply's run: the first journal record after the reply, a start (unclean) or a close (clean).
  const end = journal.find((r) => r.at > reply);
  if (!end) return { run, reply, cls: gatewayUp && reply > reportAt - PENDING_MS ? "pending" : "unexplained" };
  if (end.kind === "close") return { run, reply, cls: "unknown", cleanClose: end.at };
  return { run, reply, start: end, cls: causeOf(end, reply) };
});
const pending = classified.filter((r) => r.cls === "pending");
if (pending.length) p(`pending: ${pending.length} due turns with no event yet, the gateway still up and the reply under 30 minutes old (rerun when its use-check queue is idle): ${json(pending.map((r) => ({ runId: r.run.runId, turnId: r.run.assistantId })))}`);
// NO-EVENT turns: the rest. A pending turn is in neither bar 4 nor the storm.
const noEventRows = classified.filter((r) => r.cls !== "pending");
for (const r of noEventRows) p(`NO-EVENT ${json({ runId: r.run.runId, turnId: r.run.assistantId, uncleanEnd: r.start ? new Date(r.start.at).toISOString() : null, ...(r.cleanClose !== undefined ? { cleanClose: new Date(r.cleanClose).toISOString() } : {}), class: r.cls })}`);
const ends = [...new Set(noEventRows.filter((r) => r.start).map((r) => r.start))];
p(`unclean ends: ${ends.length}${journalNote}${notesNote}`);
for (const s of ends) p(`UNCLEAN-END ${json({ at: new Date(s.at).toISOString(), inflightAtPriorEnd: s.inflightAtPriorEnd.length, hostBootAt: s.hostBootAt === null ? null : new Date(s.hostBootAt).toISOString(), noEventTurns: noEventRows.filter((r) => r.start === s).length })}`);
const against = noEventRows.filter((r) => !EXCUSED.has(r.cls));
const excused = noEventRows.filter((r) => EXCUSED.has(r.cls));
const turnsOf = (cls) => noEventRows.filter((r) => r.cls === cls).length;
p(`bar 4 NO-EVENT tally: against it ${against.length} (crash_use_check ${turnsOf("crash_use_check")}, unknown ${turnsOf("unknown")}, unexplained ${turnsOf("unexplained")}); excused ${excused.length} (host_reboot ${turnsOf("host_reboot")}, operator ${turnsOf("operator")})`);
failing += against.length;
if (turnsOf("crash_use_check") > 0) {
  p("STOP: a crash in the use-check path");
  failing += 1;
}
{
  const times = noEventRows.map((r) => r.reply).filter((t) => Number.isFinite(t)).sort((a, b) => a - b);
  for (let i = 0; i < times.length; i += 1) {
    const inHour = times.filter((t) => t >= times[i] && t < times[i] + 3_600_000);
    if (inHour.length > 3) {
      p(`STOP: NO-EVENT storm (${inHour.length} NO-EVENT turns between ${new Date(inHour[0]).toISOString()} and ${new Date(inHour[inHour.length - 1]).toISOString()})`);
      failing += 1;
      break;
    }
  }
}

// Seeded samples, ids only, one JSON object per row. Each sample has its own generator (the seed, and the seed + 1),
// so one doesn't shift when the other's list changes; the lists sort by code unit, not by the host's locale, so a seed
// gives the same sample on any machine.
const generator = (start) => {
  let a = start >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
};
const sample = (list, rng) => {
  const copy = [...list];
  for (let i = copy.length - 1; i > 0; i -= 1) {
    const j = Math.floor(rng() * (i + 1));
    [copy[i], copy[j]] = [copy[j], copy[i]];
  }
  return copy.slice(0, sampleSize);
};
function byText(x, y) {
  return x < y ? -1 : x > y ? 1 : 0;
}
const byKey = (key) => (x, y) => byText(key(x), key(y));
const row = (kind, memoryId, run, turnId) => ({ sample: kind, memoryId, turnId: turnId ?? null, runId: run?.runId ?? null, ...(run ? howShown(run, memoryId) : { via: [], chunkIds: [], recallSha256: [], searchPositions: [] }) });
const hitRows = inWindowHits.map((j) => ({ key: `${j.line.ts}\u0000${j.line.memoryId}`, value: row("hit", j.line.memoryId, j.run, j.line.turnId) })).sort(byKey((h) => h.key));
for (const [i, h] of sample(hitRows, generator(seed)).entries()) p(`sample-hit ${i + 1} ${json(h.value)}`);
// The shown sample's population: weightable memories (core's resolveWeightableMemories, against this install's files
// and recall index, read only) shown on turns the check was due on. The rest is counted by why it was left out.
const shownPairs = windowRuns.flatMap((run) => [...new Set([...run.docIds, ...[...run.chunkIds].map(base)])].map((memoryId) => ({ run, memoryId })));
const dueIds = [...new Set(shownPairs.filter((s) => s.run.due).map((s) => s.memoryId))];
const weightable = dueIds.length ? core.resolveWeightableMemories(dueIds, { config: installConfig, paths: installPaths }) : new Map();
const excluded = { not_weightable: 0, turn_not_due: 0 };
const pairs = [];
for (const s of shownPairs) {
  if (!s.run.due) excluded.turn_not_due += 1;
  else if (!weightable.has(s.memoryId)) excluded.not_weightable += 1;
  else pairs.push({ key: `${s.run.runId}\u0000${s.memoryId}`, value: row("shown", s.memoryId, s.run, s.run.assistantId) });
}
pairs.sort(byKey((s) => s.key));
p(`shown sample population: ${pairs.length} weightable memories shown on due turns (left out: not_weightable ${excluded.not_weightable}, turn_not_due ${excluded.turn_not_due})`);
for (const [i, s] of sample(pairs, generator(seed + 1)).entries()) p(`sample-shown ${i + 1} ${json(s.value)}`);
p(`read: ${filesRead.map(([file, n]) => `${file} (${n} lines)`).join("; ")}${skippedEntries.length ? `; transcripts folder entries skipped (not .jsonl): ${skippedEntries.length}` : ""}${duplicateLines ? `; exact duplicate weight lines counted once: ${duplicateLines}` : ""}`);
console.log(out.join("\n"));
process.exitCode = failing > 0 ? 1 : pending.length > 0 ? 4 : barFourUnverified ? 3 : 0;
