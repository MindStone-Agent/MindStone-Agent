#!/usr/bin/env bash
# The memory search tool on the pi-session route (#120): mindstone_memory_search / mindstone_memory_read
# from core's shared definition, on an owner's turn only.
#   Units (no gateway):
#   U1. Relative dates resolve against a frozen clock, in the given zone (DST and weeks from Monday included).
#   U2. The tool checks every hit itself: kind, dates, no scoped record, masking, the left-out count (limit
#       and size budget), lesson as a clear empty result, and no search-window line: nothing is left unsearched (#317).
#   U3. The sqlite index searches every row (#317): a filtered search over more than 5,000 rows finds the oldest.
#   U4. memoryToolsForTurn: the owner's unscoped pi-session turn gets both tools; non-owner, tenant, a scoped
#       run, and another routing mode get none.
#   Gateway (stub model that calls the tool):
#   G1. An owner's Console turn is offered both tools; the description names the time zone (UTC here).
#   G2. A fact from a conversation 10 days old is found by date range and by kind, with its date and
#       conversation id; older, newer and a tenant's scoped record are not.
#   G3. kind memory / journal / lesson; a memory file's key is masked; read works and masks too.
#   G4. No query, kind conversation, a date range: what was said then, newest first.
#   G5. ISO dates as bounds.
#   G6. The left-out line by limit; G7. by the size budget.
#   G8. A Console user's turn has no memory tools and gets nothing from calling one.
#   G9. A tenant App Engine run, and an owner's scoped App Engine run, have none.
#   G10. A non-owner's delegated child has none; the owner's own turn does (control).
# Binds gateway port base+70; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-memory-search-tool-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 70))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Memory search tool smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- Units. A failure here is reported at the end, after the gateway checks have run too.
units_failed=""
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  resolveMemoryDateRange, runMemorySearch, MEMORY_SEARCH_MAX_OUTPUT_CHARS,
  SqliteMemoryRecallProvider, backfillSqliteMemoryIndex, runtimePathsFromEnv, sqliteMemoryDatabasePath, transcriptPathForSession,
  selectMemoryRecallProvider, memoryRecordDate,
} from "./packages/mindstone-core/dist/index.js";
import { memoryToolsForTurn } from "./packages/mindstone-gateway/dist/memory-tools.js";
const bad = [];
const iso = (ms) => new Date(ms).toISOString();

// U1. A Wednesday 23:30 in Chicago (Thursday 05:30 UTC).
const now = new Date("2026-12-03T05:30:00Z");
const expect = {
  "America/Chicago": {
    today: ["2026-12-02T06:00:00.000Z", "2026-12-03T06:00:00.000Z"],
    yesterday: ["2026-12-01T06:00:00.000Z", "2026-12-02T06:00:00.000Z"],
    "this week": ["2026-11-30T06:00:00.000Z", "2026-12-07T06:00:00.000Z"],
    "last week": ["2026-11-23T06:00:00.000Z", "2026-11-30T06:00:00.000Z"],
    "this month": ["2026-12-01T06:00:00.000Z", "2027-01-01T06:00:00.000Z"],
    // November 1 starts in daylight time (05:00 UTC), December 1 in standard time.
    "last month": ["2026-11-01T05:00:00.000Z", "2026-12-01T06:00:00.000Z"],
    "3 days ago": ["2026-11-29T06:00:00.000Z", "2026-11-30T06:00:00.000Z"],
    "1 day ago": ["2026-12-01T06:00:00.000Z", "2026-12-02T06:00:00.000Z"],
    // The day daylight time starts has 23 hours.
    "2026-03-08": ["2026-03-08T06:00:00.000Z", "2026-03-09T05:00:00.000Z"],
    "2026-11-30T10:00:00Z": ["2026-11-30T10:00:00.000Z", "2026-11-30T10:00:00.000Z"],
  },
  UTC: {
    today: ["2026-12-03T00:00:00.000Z", "2026-12-04T00:00:00.000Z"],
    "last week": ["2026-11-23T00:00:00.000Z", "2026-11-30T00:00:00.000Z"],
    "10 days ago": ["2026-11-23T00:00:00.000Z", "2026-11-24T00:00:00.000Z"],
  },
};
for (const [timeZone, cases] of Object.entries(expect)) {
  for (const [phrase, [start, end]] of Object.entries(cases)) {
    const range = resolveMemoryDateRange(phrase, { now, timeZone });
    if (range.error || iso(range.start) !== start || iso(range.end) !== end) bad.push(`U1 ${timeZone} "${phrase}": ${range.error ?? `${iso(range.start)} .. ${iso(range.end)}`}, expected ${start} .. ${end}`);
  }
}
for (const phrase of ["next week", "2026-02-30", "soon"]) {
  if (!resolveMemoryDateRange(phrase, { now, timeZone: "UTC" }).error) bad.push(`U1 "${phrase}" should not resolve`);
}

// U2. A provider that ignores every filter: the tool must apply them itself.
const hit = (id, kind, text, extra = {}) => ({ id, chunkId: `${id}#0`, sourceId: id, ordinal: 0, kind, text, score: 0.9, ...extra });
const fake = (hits) => ({ id: "fake", search: () => hits });
const run = (params, hits) => runMemorySearch(params, { provider: () => fake(hits), documents: () => [], timeZone: "UTC", now: () => now }).then((r) => r.content[0].text);
const convo = (id, at, text, scope) => hit(id, "transcript", text, { metadata: { sessionKey: "agent:console:console:admin:conv-" + id, role: "user", sourceTimestamp: at, ...(scope ? { scope } : {}) } });
const hits = [
  convo("lastweek", "2026-11-25T12:00:00Z", "U2-FACT from last week"),
  convo("thisweek", "2026-12-01T12:00:00Z", "U2-FACT from this week"),
  convo("tenant", "2026-11-25T12:00:00Z", "U2-FACT tenant scoped", { tenantId: "t1" }),
  hit("memory:memory/u2.md", "custom", "U2-FACT memory file key sk-proj-FAKEUNITKEY000011112222", { metadata: { relativePath: "memory/u2.md", sourceTimestamp: "2026-11-25T12:00:00Z" } }),
];
let text = await run({ query: "U2-FACT", since: "last week", until: "last week", kind: "conversation" }, hits);
if (!text.includes("from last week") || text.includes("from this week")) bad.push("U2 the date filter: " + text);
if (text.includes("memory file")) bad.push("U2 the kind filter let a memory file through: " + text);
if (text.includes("tenant scoped")) bad.push("U2 a scoped record surfaced: " + text);
if (!text.includes("conversation conv-lastweek") || !text.includes("2026-11-25 12:00")) bad.push("U2 a result lacks its date or conversation id: " + text);
text = await run({ query: "U2-FACT", kind: "memory" }, hits);
if (!text.includes("[redacted secret]") || text.includes("FAKEUNITKEY")) bad.push("U2 a key was not masked: " + text);
text = await run({ query: "U2-FACT", kind: "lesson" }, hits);
if (!text.includes("no lesson records") || text.includes("U2-FACT from")) bad.push("U2 lesson is not a clear empty result: " + text);
const many = Array.from({ length: 12 }, (_, i) => convo(`m${i}`, "2026-12-01T12:00:00Z", `U2-MANY ${i}`));
text = await run({ query: "U2-MANY", limit: 3 }, many);
if (!text.includes("Results: 3 shown of 12 matched") || !text.includes("9 more results left out by limit 3")) bad.push("U2 the left-out line by limit: " + text);
text = await run({ query: "U2-MANY", limit: 20 }, many);
if (/left out/.test(text)) bad.push("U2 a left-out line with nothing left out: " + text);
const big = Array.from({ length: 30 }, (_, i) => convo(`b${i}`, "2026-12-01T12:00:00Z", `U2-BIG ${i} ` + "words ".repeat(120)));
text = await run({ query: "U2-BIG", limit: 20 }, big);
if (!/more results? left out to keep this under 8000 characters/.test(text) || text.length > MEMORY_SEARCH_MAX_OUTPUT_CHARS) bad.push(`U2 the size budget (${text.length} chars): ` + text.slice(-300));
// No window any more (#317): the tool never says older chunks went unsearched.
text = await run({ query: "U2-FACT" }, hits);
if (text.includes("search window")) bad.push("U2 a search-window line, with no window: " + text);
text = await run({}, hits);
if (!text.includes("query is required")) bad.push("U2 no query and no filter should be refused: " + text);

// U3. Past the old 5,000-row window, on its own runtime (#317): the oldest row is still found.
const root3 = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "mst-window-"));
const paths3 = runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root3 });
fs.mkdirSync(paths3.transcriptDir, { recursive: true });
const line = (i) => JSON.stringify({ id: `w${i}`, sessionKey: "agent:console:console:admin:conv-window", agentId: "default", role: "user", text: `WINDOW-ROW ${i}`, timestamp: "2026-11-25T12:00:00.000Z", source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" } });
fs.writeFileSync(path.join(paths3.transcriptDir, "window.jsonl"), Array.from({ length: 5001 }, (_, i) => line(i)).join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths3, config: { memory: { vectorStore: "sqlite-vec" } } });
const sqlite = new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths3) });
const filled = await sqlite.search({ text: "WINDOW-ROW", limit: 5, search: { kinds: ["transcript"] } });
if (filled.length !== 5) bad.push("U3 a filtered search over 5,001 rows did not fill its limit: " + filled.length);
// The oldest row (w0) is the one the window left out; its own words find it now.
const oldest3 = await sqlite.search({ text: "WINDOW-ROW 0", limit: 5, search: { kinds: ["transcript"] } });
if (!oldest3.some((h) => h.chunkId.endsWith(":w0#0"))) bad.push("U3 the oldest of 5,001 rows was not found: " + oldest3.map((h) => h.chunkId).join(", "));
if ((await sqlite.search({ text: "WINDOW-ROW", limit: 5, search: { kinds: ["journal"] } })).length) bad.push("U3 kind journal returned transcript rows");
if (filled.some((h) => h.metadata?.sourceTimestamp !== "2026-11-25T12:00:00.000Z")) bad.push("U3 hits lack their stored date");
const narrow = await sqlite.search({ text: "WINDOW-ROW", limit: 5, search: { kinds: ["transcript"], since: "2026-12-01T00:00:00.000Z" } });
if (narrow.length) bad.push("U3 the date filter let older rows through");
const plain = await sqlite.search({ text: "WINDOW-ROW", limit: 5 });
if (plain.some((h) => "sourceTimestamp" in (h.metadata ?? {}))) bad.push("U3 an auto-recall query got search-tool fields");
fs.rmSync(root3, { recursive: true, force: true });

// U5. A listing over sqlite and a local document together, past the 200 candidates: the newest comes first.
const root5 = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "mst-browse-"));
const paths5 = runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root5 });
fs.mkdirSync(paths5.transcriptDir, { recursive: true });
const at5 = (i) => new Date(Date.UTC(2026, 10, 21, 0, 0, 0) + i * 60_000).toISOString();
// Ids run with dates, so a cut by chunk id would drop the newest.
const line5 = (i) => JSON.stringify({ id: `b${String(i).padStart(3, "0")}`, sessionKey: "agent:console:console:admin:conv-browse", agentId: "default", role: "user", text: `BROWSE-ROW ${i}`, timestamp: at5(i), source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" } });
fs.writeFileSync(path.join(paths5.transcriptDir, "browse.jsonl"), Array.from({ length: 250 }, (_, i) => line5(i)).join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths5, config: { memory: { vectorStore: "sqlite-vec" } } });
const combined = selectMemoryRecallProvider({
  sqlite: new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths5) }),
  localDocuments: [{ id: "local:note", kind: "doc", text: "BROWSE local note", timestamp: "2026-11-21T00:30:00.000Z" }],
  fileMemory: [],
});
text = (await runMemorySearch({ since: "2026-11-20" }, { provider: () => combined, documents: () => [], timeZone: "UTC", now: () => now })).content[0].text;
const firstResult = /\n1\. [^\n]*\n\s+([^\n]*)/.exec(text)?.[1] ?? "";
if (firstResult.trim() !== "BROWSE-ROW 249") bad.push("U5 the newest record is not first in a listing over sqlite and a local document: " + text.slice(0, 600));
fs.rmSync(root5, { recursive: true, force: true });

// U6. Journals and memory files have no stored date: a listing sorts, cuts and filters them by the date
// the tool shows (a journal's file name, else the file's change), not as the oldest records.
const root6 = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "mst-journal-"));
const paths6 = runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root6 });
fs.mkdirSync(paths6.transcriptDir, { recursive: true });
const line6 = (i) => JSON.stringify({ id: `j${String(i).padStart(3, "0")}`, sessionKey: "agent:console:console:admin:conv-journal", agentId: "default", role: "user", text: `JOURNAL-PROBE row ${i}`, timestamp: "2026-11-21T12:00:00.000Z", source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" } });
fs.writeFileSync(path.join(paths6.transcriptDir, "journal.jsonl"), Array.from({ length: 250 }, (_, i) => line6(i)).join("\n") + "\n");
fs.mkdirSync(paths6.journalDir, { recursive: true });
const journalFile = path.join(paths6.journalDir, "2026-11-30.md");
fs.writeFileSync(journalFile, "# Journal\n\nJOURNAL-PROBE the newest entry is this journal\n");
// Its file changed long before its name's date: the name's date is the one shown, and the one that counts.
fs.utimesSync(journalFile, new Date("2026-11-10T12:00:00Z"), new Date("2026-11-10T12:00:00Z"));
fs.mkdirSync(paths6.memoryDir, { recursive: true });
const memoryFile6 = path.join(paths6.memoryDir, "probe_note.md");
fs.writeFileSync(memoryFile6, "# Probe note\n\nJOURNAL-PROBE a memory file dated by its change\n");
fs.utimesSync(memoryFile6, new Date("2026-11-10T12:00:00Z"), new Date("2026-11-10T12:00:00Z"));
backfillSqliteMemoryIndex({ paths: paths6, config: { memory: { vectorStore: "sqlite-vec" } } });
const sqlite6 = () => new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths6) });
const providers6 = {
  "sqlite": sqlite6,
  "sqlite and a local document": () => selectMemoryRecallProvider({ sqlite: sqlite6(), localDocuments: [{ id: "local:j", kind: "doc", text: "JOURNAL-PROBE local", timestamp: "2026-11-21T06:00:00.000Z" }], fileMemory: [] }),
};
const run6 = (params, provider) => runMemorySearch(params, { provider, documents: () => [], timeZone: "UTC", now: () => now }).then((r) => r.content[0].text);
for (const [label, provider] of Object.entries(providers6)) {
  text = await run6({ since: "2026-11-20" }, provider);
  const first6 = /\n1\. ([^\n]*)\n\s+([^\n]*)/.exec(text);
  if (!first6 || !first6[2].includes("the newest entry is this journal") || !first6[1].includes("2026-11-30 (journal file name)")) bad.push(`U6 ${label}: the newest journal is not first in a listing: ` + text.slice(0, 500));
  text = await run6({ since: "2026-11-29", until: "2026-11-30" }, provider);
  if (!text.includes("the newest entry is this journal")) bad.push(`U6 ${label}: a journal whose file-name date is in the range was left out (its file changed outside it): ` + text.slice(0, 400));
  text = await run6({ since: "2026-11-09", until: "2026-11-10" }, provider);
  if (text.includes("the newest entry is this journal")) bad.push(`U6 ${label}: a journal was included by its file change date, not its file-name date: ` + text.slice(0, 400));
  if (!text.includes("a memory file dated by its change")) bad.push(`U6 ${label}: a memory file in the range by its change date was left out: ` + text.slice(0, 400));
}
// The provider applies the same rule before its cut: an undated row outside the range takes no slot.
const direct6 = await sqlite6().search({ text: "", limit: 10, search: { browse: true, since: "2026-11-09T00:00:00.000Z", until: "2026-11-11T00:00:00.000Z", timeZone: "UTC" } });
if (direct6.some((h) => h.kind === "journal") || !direct6.some((h) => String(h.path).endsWith("probe_note.md")) || direct6.some((h) => h.kind === "transcript")) bad.push("U6 the sqlite provider did not date undated rows by the shared rule before its cut: " + direct6.map((h) => h.path ?? h.id).join(", "));
fs.rmSync(root6, { recursive: true, force: true });

// U7. The date rule runs before the cut: more than 5,000 undated memory files changed before the range
// (all dropped by the date rule) don't hide the one transcript in it, and no window line is printed (#317).
const root7 = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "mst-undated-"));
const paths7 = runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root7 });
fs.mkdirSync(paths7.memoryDir, { recursive: true });
const old7 = new Date("2026-11-10T12:00:00Z");
for (let i = 0; i < 5005; i += 1) {
  const file = path.join(paths7.memoryDir, `note_${String(i).padStart(4, "0")}.md`);
  fs.writeFileSync(file, `# Note ${i}\n\nUNDATED-PROBE ${i}\n`);
  fs.utimesSync(file, old7, old7);
}
fs.mkdirSync(paths7.transcriptDir, { recursive: true });
fs.writeFileSync(path.join(paths7.transcriptDir, "t.jsonl"), JSON.stringify({ id: "u1", sessionKey: "agent:console:console:admin:conv-undated", agentId: "default", role: "user", text: "UNDATED-PROBE in range", timestamp: "2026-11-21T12:00:00.000Z", source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" } }) + "\n");
backfillSqliteMemoryIndex({ paths: paths7, config: { memory: { vectorStore: "sqlite-vec" } } });
text = (await runMemorySearch({ since: "2026-11-20" }, { provider: () => new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths7) }), documents: () => [], timeZone: "UTC", now: () => now })).content[0].text;
if (!text.includes("UNDATED-PROBE in range") || /UNDATED-PROBE \d/.test(text) || text.includes("search window")) bad.push("U7 5,005 undated rows out of range hid the record in range, or a window line was printed: " + text.slice(0, 400));
fs.rmSync(root7, { recursive: true, force: true });

// U8. A journal name that is no calendar date doesn't roll over: the file's change date is used.
for (const name of ["2026-02-30.md", "2026-13-01.md"]) {
  const date8 = memoryRecordDate({ kind: "journal", path: path.join(process.env.TMPDIR || os.tmpdir(), name) }, "UTC");
  if (date8?.source === "journal file name") bad.push(`U8 ${name} was read as a file-name date: ${new Date(date8.at).toISOString()}`);
}
const real8 = path.join(process.env.TMPDIR || os.tmpdir(), "mst-2026-02-28.md");
fs.writeFileSync(real8, "x");
const ok8 = memoryRecordDate({ kind: "journal", path: real8 }, "UTC");
if (ok8?.source !== "journal file name" || new Date(ok8.at).toISOString() !== "2026-02-28T00:00:00.000Z") bad.push("U8 control: a real file-name date was not read: " + JSON.stringify(ok8));
fs.rmSync(real8, { force: true });

// U4. Who gets the tools.
const cfg = { routing: { mode: "pi-session" }, memory: { vectorStore: "sqlite-vec" } };
const names = (input) => memoryToolsForTurn({ config: cfg, agentId: "default", ...input }).map((t) => t.name).sort().join(",");
if (names({ audience: "owner" }) !== "mindstone_memory_read,mindstone_memory_search") bad.push("U4 the owner's turn: " + names({ audience: "owner" }));
for (const [label, input] of [["non-owner", { audience: "non_owner" }], ["tenant", { audience: "tenant", scope: { tenantId: "t1" } }], ["tenant without scope", { audience: "tenant" }], ["owner scoped run", { audience: "owner", scope: { agentId: "default" } }]]) {
  if (names(input)) bad.push(`U4 ${label} got memory tools: ${names(input)}`);
}
if (memoryToolsForTurn({ config: { ...cfg, routing: { mode: "pi" } }, audience: "owner", agentId: "default" }).length) bad.push("U4 another routing mode got memory tools");
if (memoryToolsForTurn({ config: { ...cfg, routing: { mode: "pi-session", pi: { noExtensions: true } } }, audience: "owner", agentId: "default" }).length) bad.push("U4 routing.pi.noExtensions still gave the owner memory tools");

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- Seed the runtime: conversations dated in the past, a tenant's scoped record, a memory file, a journal.
node --input-type=module <<'JS' || fail "seeding"
import fs from "node:fs";
import path from "node:path";
import { backfillSqliteMemoryIndex, runtimePathsFromEnv, transcriptPathForSession } from "./packages/mindstone-core/dist/index.js";
const paths = runtimePathsFromEnv();
const day = (n) => { const d = new Date(); d.setUTCHours(12, 0, 0, 0); d.setUTCDate(d.getUTCDate() - n); return d.toISOString(); };
const source = { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" };
const write = (sessionKey, entries) => {
  const file = transcriptPathForSession(sessionKey, { paths });
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.appendFileSync(file, entries.map((e, i) => JSON.stringify({ id: `${e.id ?? i}`, sessionKey, agentId: "default", role: e.role ?? "user", text: e.text, timestamp: e.at, source, ...(e.metadata ? { metadata: e.metadata } : {}) })).join("\n") + "\n");
};
write("agent:console:console:smoke-admin:conv-old", [{ id: "o1", text: "ORCHID-7781 the launch code word is bluebird", at: day(10) }, { id: "o2", role: "assistant", text: "Noted the ORCHID-7781 code word.", at: day(10) }]);
write("agent:console:console:smoke-admin:conv-older", [{ id: "f1", text: "ORCHID-7781 forty days back the word was heron", at: day(40) }]);
write("agent:console:console:smoke-admin:conv-today", [{ id: "t1", text: "ORCHID-7781 today the word is sparrow", at: day(0) }]);
write("app:a1:tenant:t1:default", [{ id: "x1", text: "ORCHID-7781 TENANT-SCOPED the word is falcon", at: day(10), metadata: { scope: { appId: "a1", tenantId: "t1", agentId: "default" } } }]);
write("agent:console:console:smoke-admin:conv-trim", Array.from({ length: 12 }, (_, i) => ({ id: `tr${i}`, text: `TRIMTEST entry ${i}`, at: day(1) })));
write("agent:console:console:smoke-admin:conv-size", Array.from({ length: 25 }, (_, i) => ({ id: `sz${i}`, text: `SIZETEST entry ${i} ` + "padding words ".repeat(40), at: day(2) })));
fs.mkdirSync(paths.memoryDir, { recursive: true });
fs.writeFileSync(path.join(paths.memoryDir, "orchid_fact.md"), "# Orchid fact\n\nORCHID-7781 memory file: the vault phrase is marigold. Key sk-proj-FAKEMEMKEY000011112222\n");
fs.mkdirSync(paths.journalDir, { recursive: true });
fs.writeFileSync(path.join(paths.journalDir, `${day(20).slice(0, 10)}.md`), "# Journal\n\nORCHID-7781 journal entry about tulips\n");
const result = backfillSqliteMemoryIndex({ config: { memory: { vectorStore: "sqlite-vec" } } });
if (!result.transcriptDocuments || !result.fileDocuments) { console.error("nothing was indexed: " + JSON.stringify(result)); process.exit(1); }
fs.writeFileSync(path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "days.json"), JSON.stringify({ d10: day(10).slice(0, 10), d39: day(39).slice(0, 10), d41: day(41).slice(0, 10), d20: day(20).slice(0, 10) }));
JS

export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl"
export STUB_OPENAI_SENTINELS="resolved in the UTC time zone"
: >"${STUB_OPENAI_RECORD}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "none" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/m1" }, helper: { id: "helper", defaultModel: "stub/m1", description: "Answers delegated questions" } };
// No automatic recall. Turns are still indexed after each reply (#317), by their words (no embedder):
// the checks below are dated, or of other kinds, so the indexed tool calls do not reach them.
c.memory = { ...(c.memory ?? {}), vectorStore: "sqlite-vec", autoRecall: false };
delete c.memory.embeddingProvider;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
# The gateway resolves dates in UTC: TZ unset.
env -u TZ ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const days = JSON.parse(fs.readFileSync(`${root}/days.json`, "utf8"));
const bad = [];
const records = () => fs.readFileSync(process.env.STUB_OPENAI_RECORD, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((r) => r.trigger !== undefined);
const configPath = `${root}/mindstone/config.json`;
const setConfig = (change) => { const c = JSON.parse(fs.readFileSync(configPath, "utf8")); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const MEMORY_TOOLS = ["mindstone_memory_search", "mindstone_memory_read"];
let n = 0;
async function chat(role, text) {
  n += 1;
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}`, "x-mindstone-conversation-id": `mst-${n}` },
    body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }),
  });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${n}: status ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
async function appRun(body, text) {
  const res = await fetch(`${process.env.BASE}/agents/default/runs`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ ...body, input: text }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`app run: status ${res.status} ${raw.slice(0, 300)}`);
}
const call = (tool, args) => `M-CALL ${tool} ${JSON.stringify(args)}`;
// The tool's answer for a trigger: the follow-up request carries it.
const toolResult = (trigger) => records().filter((r) => r.trigger === trigger).at(-1)?.toolMessages?.[0] ?? "";
const firstRequest = (trigger) => records().find((r) => r.trigger === trigger);
const owner = async (args, tool = "mindstone_memory_search") => { const t = call(tool, args); await chat("admin", t); return toolResult(t); };

// G1.
let t = call("mindstone_memory_search", { query: "ORCHID-7781", kind: "conversation", since: "10 days ago", until: "10 days ago" });
await chat("admin", t);
const g1 = firstRequest(t);
if (!g1 || !MEMORY_TOOLS.every((name) => g1.tools.includes(name))) bad.push("G1 the owner's turn was not offered both memory tools: " + g1?.tools);
if (!g1?.sentinels.includes("resolved in the UTC time zone")) bad.push("G1 the tool description does not name the time zone");

// G2.
let out = toolResult(t);
if (!out.includes("bluebird")) bad.push("G2 the 10-day-old fact was not found by date range and kind: " + out);
if (!out.includes(`${days.d10} 12:00`) || !out.includes("conversation conv-old")) bad.push("G2 a result lacks its date or conversation id: " + out);
if (/heron|sparrow/.test(out)) bad.push("G2 records outside the range came back: " + out);
if (/TENANT-SCOPED|falcon/.test(out)) bad.push("G2 a tenant's scoped record reached the owner's search: " + out);
if (/memory file|tulips/.test(out)) bad.push("G2 kind conversation let other kinds through: " + out);

// G3.
out = await owner({ query: "ORCHID-7781", kind: "memory" });
if (!out.includes("marigold") || /bluebird|heron|sparrow|tulips/.test(out)) bad.push("G3 kind memory: " + out);
if (out.includes("FAKEMEMKEY") || !out.includes("[redacted secret]")) bad.push("G3 the memory file's key was not masked: " + out);
out = await owner({ query: "ORCHID-7781", kind: "journal" });
if (!out.includes("tulips") || !out.includes(`${days.d20} (journal file name)`) || /marigold|bluebird/.test(out)) bad.push("G3 kind journal: " + out);
out = await owner({ query: "ORCHID-7781", kind: "lesson" });
if (!out.includes("no lesson records") || /bluebird|marigold/.test(out)) bad.push("G3 kind lesson is not a clear empty result: " + out);
out = await owner({ id: "orchid_fact.md" }, "mindstone_memory_read");
if (!out.includes("marigold") || out.includes("FAKEMEMKEY")) bad.push("G3 read did not return the file masked: " + out);
// Read opens only discovered memory documents: never a real file outside them, by absolute or ../ path.
for (const [id, leak] of [[configPath, /"routing"|pi-session/], ["/etc/hosts", /localhost/], ["../mindstone/config.json", /"routing"|pi-session/], ["../../../../../../etc/hosts", /localhost/]]) {
  out = await owner({ id }, "mindstone_memory_read");
  if (!out.includes("No MindStone memory document matched") || leak.test(out)) bad.push(`G3 read of ${id} was not refused, or leaked the file: ` + out.slice(0, 300));
}

// G4.
out = await owner({ kind: "conversation", since: "10 days ago", until: "10 days ago" });
if (!out.includes("no query: newest first") || !out.includes("bluebird") || /heron|sparrow|TRIMTEST|SIZETEST/.test(out)) bad.push("G4 listing a day's conversations: " + out);
if (out.indexOf("Noted the ORCHID-7781") < 0) bad.push("G4 the assistant's reply that day is missing: " + out);

// G5.
out = await owner({ query: "ORCHID-7781", since: days.d41, until: days.d39 });
if (!out.includes("heron") || /bluebird|sparrow/.test(out)) bad.push("G5 ISO date bounds: " + out);

// G6, G7.
out = await owner({ query: "TRIMTEST", limit: 3 });
if (!out.includes("Results: 3 shown of 12 matched") || !out.includes("9 more results left out by limit 3")) bad.push("G6 the left-out line by limit: " + out);
out = await owner({ query: "SIZETEST", limit: 20 });
if (!/more results? left out to keep this under 8000 characters/.test(out)) bad.push("G7 the left-out line by size: " + out.slice(-400));

// G8.
t = call("mindstone_memory_search", { query: "ORCHID-7781" });
await chat("user", t);
const g8 = firstRequest(t);
if (!g8) bad.push("G8 control: the Console user's turn never reached the model");
else if (g8.tools.some((name) => MEMORY_TOOLS.includes(name))) bad.push("G8 a Console user's turn was offered memory tools: " + g8.tools);
if (/bluebird|marigold|heron/.test(toolResult(t))) bad.push("G8 a Console user got memory by calling the tool: " + toolResult(t));

// G9.
const t9 = call("mindstone_memory_search", { query: "ORCHID-7781 tenant" });
await appRun({ appId: "a1", tenantId: "t1" }, t9);
const g9 = firstRequest(t9);
if (!g9) bad.push("G9 control: the tenant run never reached the model");
else if (g9.tools.some((name) => MEMORY_TOOLS.includes(name))) bad.push("G9 a tenant run was offered memory tools: " + g9.tools);
if (/bluebird|marigold|heron|falcon/.test(toolResult(t9))) bad.push("G9 a tenant run got memory by calling the tool: " + toolResult(t9));
const t9b = call("mindstone_memory_search", { query: "ORCHID-7781 scoped owner" });
await appRun({}, t9b);
const g9b = firstRequest(t9b);
if (!g9b) bad.push("G9 control: the owner's App Engine run never reached the model");
else if (g9b.tools.some((name) => MEMORY_TOOLS.includes(name))) bad.push("G9 a scoped App Engine run was offered memory tools: " + g9b.tools);

// G10.
setConfig((c) => { c.routing.delegation = { nonOwner: true, agents: ["helper"] }; c.routing.nonOwnerAgents = ["helper"]; });
await chat("user", "P-ONE");
const child = records().filter((r) => r.trigger === "C-ECHO please answer").at(-1);
if (!child) bad.push("G10 control: the non-owner's child was never asked");
else if (child.tools.some((name) => MEMORY_TOOLS.includes(name))) bad.push("G10 a non-owner's delegated child was offered memory tools: " + child.tools);
setConfig((c) => { delete c.routing.delegation; delete c.routing.nonOwnerAgents; });
fs.writeFileSync(process.env.STUB_OPENAI_RECORD, "");
await chat("admin", "P-ONE");
const ownerParent = records().find((r) => r.trigger === "P-ONE");
if (!ownerParent || !MEMORY_TOOLS.every((name) => ownerParent.tools.includes(name))) bad.push("G10 control: the owner's turn should have the memory tools beside delegate: " + ownerParent?.tools);

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
[[ -z "${units_failed}" ]] || fail "unit checks (see above)"

echo "PASS: memory search on the pi-session route: an owner's turn finds an older conversation's fact by date range and by kind, with its date and conversation id; memory, journal and lesson kinds; ISO and relative dates (frozen clock, zones, DST); no query lists a period newest first; the left-out count by limit and by size; masking; no search-window line (the index searches every row); non-owner, tenant, scoped and delegated non-owner turns have no memory tools"
