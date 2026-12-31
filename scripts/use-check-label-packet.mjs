#!/usr/bin/env node
// The labeler's packet for the use check's trial (#199 part 1): for each row of the blind list, the turn's user
// message, the memory as the agent was shown it, and the reply, with what would tell the labeler the check's answer
// taken out.
//
//   node scripts/use-check-label-packet.mjs --data <dataDir> --list <blind list .jsonl> --out <new folder>
//        [--transcripts <dir>]
//
// THE PACKET HOLDS OWNER TEXT BY DESIGN (messages, replies, memories): it stays on the install, like the data dir it
// is read from. Run it on the install's host, and give the folder to the labeler there. A row can name any turn this
// data dir holds, another person's conversation on the same install included: the list decides, and the packet writes
// that turn in full.
//
// Safety: it reads the install read only (files, and the recall index opened read-only) and writes only into --out,
// a folder outside the data dir, made 0700, each row file 0600: one that is inside the data dir (by its real path), a
// symbolic link, or a folder that already holds anything is refused, with exit 2 and nothing written. --out is made
// when it doesn't exist (its parent must). No network: it imports no client and asks nothing. It reads the built core
// (npm run build:mindstone first). The data dir's default layout is read (<dataDir>/memory, journals,
// vectors/memory.sqlite, config.json); the MINDSTONE_AGENT_*_DIR overrides of the environment aren't applied. A
// transcript that isn't a regular file (a symbolic link) is refused: exit 2, named.
//
// The blind list: one JSON object per line, the count script's sample rows (scripts/report-use-check-trial.mjs, its
// "sample" key optional): memoryId, turnId, via (recall, search, read), chunkIds, recallSha256, searchPositions
// ([{ search, position }], from 1). Per row it writes <out>/row-<n>.json (n from 1, in the list's order):
//   - labelable: true, or false with `unlabelable` (each reason): a row is labelable only when every way it says the
//     memory was shown can be shown faithfully. An injected chunk is faithful when its text, rebuilt now, matches the
//     recall event's sha256 for that chunk; a search snippet when its chunk was also injected on the turn and matches
//     that hash (a search records no hash of its own); a read when the turn's own memory_tool_found read ids name the
//     memory. Unlabelable rows are written (with no text for what isn't faithful) and are left out of the labeled
//     counts; the packet prints `unlabelable N` and their rows' ids;
//   - userMessage: the owner's message of the turn;
//   - shown: each way the memory was shown on that turn, with its text only when faithful: the injected chunk; the
//     search snippet at its position (as mindstone_memory_search shows it, core's memorySearchSnippet); the document as
//     the memory read opened it (its text now, masked as the read masks it). A chunk's text comes from the recall index
//     (vectors/memory.sqlite); an install with no index (memory.vectorStore "memory") has one chunk per memory file,
//     `<id>#0`, which core's localRecallChunk rebuilds from the file;
//   - turn: the turn's other entries in order (role, the event's name, its text, its tool calls);
//   - reply: the reply's text and its tool calls.
// Taken out everywhere: the `hits` and `last_applied` front-matter keys of a memory's text, every use-check event
// (memory_experiential_weighting) and memory feedback event (agent_memory_feedback), and every memory_feedback tool
// call (an entry for it, or a tool-call block in an entry's content).
//
// Exit codes: 0 written; 2 refused or an input error (named on stderr, a list row whose turn isn't in the transcripts
// included), with nothing written: every row is built before the first file is written.
import { createHash } from "node:crypto";
import { lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, join, resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";

const USAGE = "usage: node scripts/use-check-label-packet.mjs --data <dataDir> --list <blind list .jsonl> --out <new folder> [--transcripts <dir>]";
const fail = (message) => {
  console.error(message);
  process.exit(2);
};
const FLAGS = new Set(["data", "list", "out", "transcripts"]);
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
const data = given.get("data");
const list = given.get("list");
const outArg = given.get("out");
if (!data || !list || !outArg) fail(USAGE);
const kindOf = (path) => {
  try {
    const stat = lstatSync(path);
    return stat.isSymbolicLink() ? "link" : stat.isFile() ? "file" : stat.isDirectory() ? "dir" : "other";
  } catch {
    return "missing";
  }
};
if (kindOf(data) !== "dir") fail(`not found: ${data} (the data dir)`);
if (kindOf(list) !== "file") fail(`not found: ${list} (the blind list)`);
const transcriptDir = given.get("transcripts") ?? join(data, "transcripts");
if (kindOf(transcriptDir) !== "dir") fail(`not found: ${transcriptDir} (the transcripts folder)`);

// --- The output folder: outside the data dir by its real path, not a link, empty (or made here). ---
const out = resolve(outArg);
const dataReal = realpathSync(data);
const inside = (path, root) => path === root || path.startsWith(root + sep);
const outKind = kindOf(out);
if (outKind === "link") fail(`refused: --out ${out} is a symbolic link`);
if (outKind !== "missing" && outKind !== "dir") fail(`refused: --out ${out} isn't a folder`);
if (outKind === "dir" && readdirSync(out).length > 0) fail(`refused: --out ${out} already holds files; give an empty or new folder`);
// The real path of the folder, or of its parent when it is made here: never inside the data dir.
const parent = dirname(out);
if (outKind === "missing" && kindOf(parent) !== "dir") fail(`refused: --out's parent ${parent} isn't a folder`);
const outReal = outKind === "dir" ? realpathSync(out) : join(realpathSync(parent), out.slice(parent.length + 1));
if (inside(outReal, dataReal) || inside(dataReal, outReal)) fail(`refused: --out ${out} is inside the data dir (or holds it); the packet goes outside it`);

// --- Inputs, read only. ---
const jsonl = (file) => readFileSync(file, "utf8").split("\n").filter((l) => l.trim()).map((l, i) => {
  try {
    return JSON.parse(l);
  } catch {
    return fail(`unreadable: ${file} line ${i + 1} isn't JSON; nothing is written`);
  }
});
const rows = jsonl(list);
const core = await import(new URL("../packages/mindstone-core/dist/index.js", import.meta.url));
const paths = core.runtimePathsFromEnv({ MINDSTONE_AGENT_DATA_DIR: data, MINDSTONE_AGENT_RUNTIME_DIR: dirname(data), MINDSTONE_AGENT_ROOT: dirname(dirname(data)) });
let config;
const configPath = join(data, "config.json");
if (kindOf(configPath) === "file") {
  try {
    config = JSON.parse(readFileSync(configPath, "utf8"));
  } catch {
    fail(`unreadable: ${configPath} isn't JSON`);
  }
}

// The turns: each run's entries in order, its owner message (the user entry before the run's first entry) and reply.
const transcriptEntries = readdirSync(transcriptDir).sort();
const notRegular = transcriptEntries.filter((f) => f.endsWith(".jsonl") && kindOf(join(transcriptDir, f)) !== "file");
if (notRegular.length) fail(`refused: transcripts that aren't regular files: ${notRegular.join(", ")}`);
const runs = new Map();
const runOfReply = new Map();
for (const file of transcriptEntries.filter((f) => f.endsWith(".jsonl"))) {
  let waiting;
  for (const entry of jsonl(join(transcriptDir, file))) {
    if (entry?.role === "user") waiting = entry;
    if (typeof entry?.runId !== "string") continue;
    let run = runs.get(entry.runId);
    if (!run) {
      run = { user: undefined, reply: undefined, entries: [], recall: new Map(), searches: [], reads: new Set() };
      runs.set(entry.runId, run);
    }
    // The use check's event can land after the next message: it takes no message into its run.
    if (waiting && entry.metadata?.event !== "memory_experiential_weighting") {
      if (!run.user) run.user = waiting;
      waiting = undefined;
    }
    run.entries.push(entry);
    if (entry.role === "assistant" && typeof entry.id === "string") {
      run.reply = entry;
      runOfReply.set(entry.id, entry.runId);
    }
    const meta = entry.metadata ?? {};
    if (meta.event === "memory_recall_injected" && Array.isArray(meta.hits)) for (const hit of meta.hits) if (typeof hit?.chunkId === "string") run.recall.set(hit.chunkId, hit.sha256);
    if (meta.event === "memory_tool_found" && meta.tool === "search" && Array.isArray(meta.ids)) run.searches.push(meta.ids);
    if (meta.event === "memory_tool_found" && meta.tool === "read" && Array.isArray(meta.ids)) for (const id of meta.ids) if (typeof id === "string") run.reads.add(id);
  }
}

// --- What is taken out. ---
const REMOVED_EVENTS = new Set(["memory_experiential_weighting", "agent_memory_feedback"]);
const REMOVED_KEYS = new Set(["hits", "last_applied"]);
const isFeedbackCall = (block) => block && typeof block === "object" && (block.name === "memory_feedback" || block.toolName === "memory_feedback");
const BOM = String.fromCharCode(0xfeff);
const withoutWeightKeys = (text) => {
  const bom = text.startsWith(BOM) ? BOM : "";
  const rest = text.slice(bom.length);
  const m = /^(---\r?\n)([\s\S]*?)(\r?\n---(?:\r?\n|$))/.exec(rest);
  if (!m) return text;
  const kept = m[2].split(/\r?\n/).filter((line) => !REMOVED_KEYS.has(/^([A-Za-z_][\w-]*)\s*:/.exec(line)?.[1] ?? ""));
  return `${bom}${m[1]}${kept.join("\n")}${m[3]}${rest.slice(m[0].length)}`;
};
const toolCalls = (entry) => (Array.isArray(entry?.content) ? entry.content.filter((block) => block && typeof block === "object" && /tool/i.test(String(block.type ?? "")) && !isFeedbackCall(block)).map((block) => ({ name: block.name ?? block.toolName ?? null, arguments: block.arguments ?? block.input ?? null })) : []);
const turnEntry = (entry) => ({ role: entry.role, ...(entry.metadata?.event ? { event: entry.metadata.event } : {}), text: typeof entry.text === "string" ? entry.text : null, toolCalls: toolCalls(entry) });
const keptInTurn = (entry) => !REMOVED_EVENTS.has(entry.metadata?.event) && !isFeedbackCall(entry.metadata) && !isFeedbackCall(entry);

// --- The memory as shown: a chunk's text from the recall index, or, with no index, rebuilt from its memory file. ---
let db;
let documents;
const fileDocuments = () => (documents ??= core.discoverFileMemoryDocuments({ config, paths }));
const indexFile = core.sqliteMemoryDatabasePath(paths);
const hasIndex = kindOf(indexFile) === "file";
const chunkText = (chunkId) => {
  if (hasIndex) {
    db ??= new DatabaseSync(indexFile, { readOnly: true });
    const row = db.prepare("SELECT text FROM memory_chunks WHERE chunk_id = ?").get(chunkId);
    return typeof row?.text === "string" ? { text: row.text } : { note: "the recall index no longer holds this chunk" };
  }
  // No index (memory.vectorStore "memory"): the local recall provider's one chunk per memory file.
  for (const doc of fileDocuments()) {
    const chunk = core.localRecallChunk(doc);
    if (chunk.chunkId === chunkId) return { text: chunk.text };
  }
  return { note: "this install keeps no recall index (memory.vectorStore isn't sqlite-vec) and no memory file's one chunk has this id; the text can't be shown" };
};
const documentText = (id) => {
  const doc = fileDocuments().find((d) => d.id === id);
  return doc ? core.redactSecrets(doc.text.trim()) : undefined;
};
const base = (id) => String(id).replace(/#\d+$/, "");
const sha = (text) => createHash("sha256").update(text).digest("hex");

const packets = rows.map((row, index) => {
  const runId = runOfReply.get(row?.turnId);
  const run = runId ? runs.get(runId) : undefined;
  if (!run || !run.reply) fail(`row ${index + 1}: no reply entry with turn id ${JSON.stringify(row?.turnId)} in the transcripts; nothing is written`);
  const via = Array.isArray(row.via) ? row.via : [];
  const shown = [];
  const unlabelable = [];
  if (via.includes("recall")) {
    for (const chunkId of (Array.isArray(row.chunkIds) ? row.chunkIds : []).filter((id) => run.recall.has(id))) {
      const got = chunkText(chunkId);
      const expected = run.recall.get(chunkId);
      const verified = typeof got.text === "string" && typeof expected === "string" && sha(got.text) === expected;
      if (!verified) unlabelable.push(`recall ${chunkId}: not verified against the recall hash`);
      shown.push({ via: "recall", chunkId, verified, ...(verified ? { text: withoutWeightKeys(got.text) } : { note: typeof expected !== "string" ? "the recall event holds no hash for this chunk" : got.note ?? "the chunk's text differs from what was injected (the hash doesn't match)" }) });
    }
  }
  if (via.includes("search")) {
    for (const at of Array.isArray(row.searchPositions) ? row.searchPositions : []) {
      const chunkId = run.searches[(at?.search ?? 0) - 1]?.[(at?.position ?? 0) - 1];
      if (typeof chunkId !== "string" || (base(chunkId) !== row.memoryId && chunkId !== row.memoryId)) {
        unlabelable.push(`search ${at?.search ?? "?"}:${at?.position ?? "?"}: the turn's search shows another memory there`);
        shown.push({ via: "search", search: at?.search ?? null, position: at?.position ?? null, note: "the turn's search shows another memory at this position" });
        continue;
      }
      const got = chunkText(chunkId);
      // A search records no hash: its snippet is faithful only when the same chunk was injected on the turn and matches.
      const expected = run.recall.get(chunkId);
      const verified = typeof got.text === "string" && typeof expected === "string" && sha(got.text) === expected;
      if (!verified) unlabelable.push(`search ${at.search}:${at.position} ${chunkId}: not verified against a recall hash`);
      shown.push({ via: "search", search: at.search, position: at.position, chunkId, verified, ...(verified ? { text: core.memorySearchSnippet(withoutWeightKeys(got.text)) } : { note: got.note ?? (typeof expected !== "string" ? "a search records no hash, and this chunk wasn't injected on the turn" : "the chunk's text differs from what was injected (the hash doesn't match)") }) });
    }
  }
  if (via.includes("read")) {
    if (!run.reads.has(row.memoryId)) {
      unlabelable.push("read: the turn's reads don't include this memory");
      shown.push({ via: "read", note: "the turn's reads don't include this memory" });
    } else {
      const text = documentText(row.memoryId);
      if (text === undefined) unlabelable.push("read: no memory file with this id now");
      shown.push({ via: "read", ...(text === undefined ? { note: "no memory file with this id now" } : { text: withoutWeightKeys(text) }) });
    }
  }
  return {
    row: index + 1,
    memoryId: row.memoryId,
    turnId: row.turnId,
    labelable: unlabelable.length === 0,
    ...(unlabelable.length ? { unlabelable } : {}),
    userMessage: typeof run.user?.text === "string" ? run.user.text : null,
    shown,
    turn: run.entries.filter((entry) => entry !== run.user && entry !== run.reply && keptInTurn(entry)).map(turnEntry),
    reply: { text: typeof run.reply.text === "string" ? run.reply.text : null, toolCalls: toolCalls(run.reply) },
  };
});
try {
  db?.close();
} catch {
  // already closed
}
if (outKind === "missing") mkdirSync(out, { mode: 0o700 });
for (const packet of packets) writeFileSync(join(out, `row-${packet.row}.json`), `${JSON.stringify(packet, null, 2)}\n`, { flag: "wx", mode: 0o600 });
const unlabelableRows = packets.filter((packet) => !packet.labelable);
console.log(`wrote ${packets.length} row(s) to ${out} (owner text: keep it on the install)`);
// Ids only: which rows can't be labeled faithfully, so the labeled counts leave them out.
console.log(`unlabelable ${unlabelableRows.length}${unlabelableRows.length ? ` ${JSON.stringify(unlabelableRows.map((packet) => ({ row: packet.row, memoryId: packet.memoryId, turnId: packet.turnId })))}` : ""}`);
