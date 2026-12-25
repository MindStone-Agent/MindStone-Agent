#!/usr/bin/env bash
# Knowledge base document upload through the admin API (#279), gateway side.
#   1. unit: a file name as a title, the stored header, a sources folder that
#      is a link, links inside it
#   2. upload a .md and a .txt into a persona's private KB: stored under
#      generated names with the text as sent, listed with title, size and
#      added time, indexed in the background, recalled in a chat with the
#      original file name as the citation
#   3. remove: the fact is no longer recalled; removing the last document
#      removes the index; files put there another way are refused
#   4. refusals: other types, large requests (while /health stays quick),
#      large documents, NUL, invalid UTF-8, names with paths, line breaks and
#      bidirectional marks, duplicates, unknown KBs and ids, a linked sources
#      folder, a full KB, callers who are not admins
#   5. ten uploads cause at most two index runs; an embedder that fails, or
#      none, leaves the document stored and found by words: the state is
#      "ready" with a message that says so
#   6. audit lines carry ids and sizes, never the text, a title or a host path
#   7. parts: an uploaded document is indexed as parts that hold all of its
#      text (unit, section 1b: sizes, paragraphs kept whole, headings, hostile
#      5 MiB inputs under a time bound, the knowledge bases' own word match
#      (any script, short words with a digit, pairs of characters for scripts
#      written without spaces, common words), a byte order mark, a header
#      written by hand, staging folders left behind,
#      a host-placed fixture's index unchanged, recall of a fact in the last
#      paragraph by words and by meaning, a few parts of one document a turn,
#      the recall budget, removal, the limit of parts, recall time at the
#      limits) and through the gateway (section 3b: a long .txt and a long
#      .md recalled with the title cited, removal, a KB past the limit of
#      parts, /health while a document of the largest size is indexed)
#   8. the agent's own documents, the shared knowledge base "documents"
#      (section 7): a fresh runtime with no personas; the list before the
#      first upload creates nothing; a refused first upload leaves nothing;
#      the first upload makes the knowledge base, and an owner's chat with no
#      persona recalls the document with no restart and no config change; who
#      else recalls it (a regular user, App Engine runs, personas); the CLI;
#      removal; links and a host-made knowledge base; callers who are not
#      admins; the audit log
#   9. a fresh install with no embedding provider (section 8, on the shared
#      knowledge base): recall by words in several languages, in lists, tables
#      and code blocks; questions that match nothing; ten earlier chats that
#      repeat the question; a part that holds a third of the question's
#      words after eight earlier chats; a run that fails for a reason the
#      state does not show, and the retry its message names (for a private
#      knowledge base in section 5); a stop between an upload and its index run; a
#      document changed on the host; removal asked about at once; the same
#      questions with the embedding stub
# Binds stub port base+60 and gateway port base+61. Synthetic strings only.
# MINDSTONE_SMOKE_KB_UPLOAD_ONLY=shared runs sections 7 and 8 alone, for work on them:
# such a run ends with its own line and is not a pass of this smoke.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-kbupload-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
EMBED_PORT="$((SMOKE_PORT_BASE + 60))"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 61))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${embed_pid:-}" ]]; then kill "${embed_pid}" >/dev/null 2>&1 || true; wait "${embed_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
  # Without the pass line the run failed, whatever status the shell had (an
  # unbound variable under an EXIT trap leaves bash 3.2 with 0).
  [[ "${smoke_passed:-}" == 1 ]] || exit 1
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export KBU_TOKEN="kb-upload-smoke-service-token"
export KBU_ADMIN_TOKEN="kb-upload-smoke-admin-token"
export CAPTURE="${TEMP_RUNTIME}/capture.jsonl" MINDSTONE_AGENT_MOCK_CAPTURE=1
export EMBEDDER_BASE_URL="http://127.0.0.1:${EMBED_PORT}/v1"
export EMBEDDER_TIMEOUT_MS=1500
export EMBED_PORT
cd "${PROJECT_ROOT}"
echo "== KB upload smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
STUB="http://127.0.0.1:${EMBED_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
REQ="${TEMP_RUNTIME}/request.json"
SEEN="${TEMP_RUNTIME}/all-bodies.txt"
RUNTIME_NAME="$(basename "${TEMP_RUNTIME}")"
fail() { echo "$*" >&2; exit 1; }
ONLY="${MINDSTONE_SMOKE_KB_UPLOAD_ONLY:-}"
[[ -z "${ONLY}" || "${ONLY}" == shared ]] || fail "MINDSTONE_SMOKE_KB_UPLOAD_ONLY takes only: shared"

# A stub embedder: dock and gate words share a direction, so a question can
# match by meaning. Modes: ok, fail (HTTP 500), slow (2.5 s a request).
node --input-type=module <<'NODE' >"${TEMP_RUNTIME}/embedder.log" 2>&1 &
import { createServer } from "node:http";
const state = { mode: "ok", requests: 0 };
const vectorFor = (text) => (/\b(dock|gate|badge|supervisor)\b/i.test(text) ? [1, 0, 0] : [0, 0, 1]);
createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    const raw = Buffer.concat(chunks).toString("utf8");
    const json = (status, body) => { res.writeHead(status, { "content-type": "application/json" }); res.end(JSON.stringify(body)); };
    if (req.url === "/_test/state") return json(200, state);
    if (req.url === "/_test/mode") { state.mode = JSON.parse(raw).mode; state.requests = 0; return json(200, {}); }
    if (req.method !== "POST" || req.url !== "/v1/embeddings") return json(404, {});
    const body = JSON.parse(raw);
    const input = Array.isArray(body.input) ? body.input : [body.input];
    state.requests += 1;
    if (state.mode === "fail") return json(500, { error: { message: "stub embedder is down" } });
    const answer = () => json(200, { object: "list", model: body.model, data: input.map((text, index) => ({ object: "embedding", index, embedding: vectorFor(text) })) });
    if (state.mode === "slow") setTimeout(answer, 2500); else answer();
  });
}).listen(Number(process.env.EMBED_PORT), "127.0.0.1");
NODE
embed_pid=$!
stub_mode() { curl -s -X POST -d "{\"mode\":\"$1\"}" "${STUB}/_test/mode" >/dev/null; }
stub_requests() { node -e 'fetch(process.argv[1]).then((r)=>r.json()).then((s)=>console.log(s.requests))' "${STUB}/_test/state"; }
for _ in $(seq 1 20); do curl -s "${STUB}/_test/state" >/dev/null 2>&1 && break; sleep 0.3; done

set_config() { # set_config <python statements on c>
  CFG_EDIT="$1" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
exec(os.environ["CFG_EDIT"])
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
python3 - <<'PY'
import json, os, pathlib
data = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone"
p = data / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "KBU_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "KBU_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "kbupload", "captureFile": os.environ["CAPTURE"]}}
c["memory"] = {"autoRecall": True, "embeddingProvider": "ollama:kbupload-stub"}
c["personas"] = {"active": "keeper"}
p.write_text(json.dumps(c, indent=2) + "\n")
def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text(text)
write(data / "personas" / "keeper" / "PERSONA.md", "# Keeper\n\nKeeps the site's documents.\n")
kbs = data / "personas" / "keeper" / "knowledgebases"
# A KB whose sources folder is a link to a folder outside it.
write(kbs / "linked" / "kb.json", json.dumps({"name": "Linked"}))
(data / "outside-sources").mkdir()
os.symlink(data / "outside-sources", kbs / "linked" / "sources")
# A KB at the document limit, and one at the size limit, filled on the host.
write(kbs / "full" / "kb.json", json.dumps({"name": "Full"}))
for n in range(200):
    write(kbs / "full" / "sources" / f"host-{n:03d}.md", f"# Host {n}\n\nHost file {n}.\n")
write(kbs / "heavy" / "kb.json", json.dumps({"name": "Heavy"}))
for n in range(4):
    write(kbs / "heavy" / "sources" / f"big-{n}.md", "x" * (5 * 1024 * 1024))
PY

if [[ -z "${ONLY}" ]]; then
# --- 1. Unit.
npx tsx <<'TS'
import assert from "node:assert/strict";
import { existsSync, mkdirSync, readdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { KB_DOCUMENT_ID, KB_DOCUMENT_LIMITS, KbDocumentError, documentTitleFromFileName, listKbDocuments, removeKbDocument, storeKbDocument, uploadedDocumentHeader } from "./packages/mindstone-core/src/knowledgebase/documents.ts";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "unit");
const title = (raw: unknown) => documentTitleFromFileName(raw);
assert.deepEqual(title("Notes.md"), { title: "Notes.md", type: "md" });
assert.deepEqual(title("LOG.TXT"), { title: "LOG.TXT", type: "txt" });
assert.deepEqual(title("../../etc/passwd.md"), { title: "passwd.md", type: "md" }, "only the last path segment is kept");
assert.deepEqual(title("C:\\Users\\a\\win.txt"), { title: "win.txt", type: "txt" });
assert.deepEqual(title("a\nb\r\n\tc.md"), { title: "a b c.md", type: "md" }, "one line");
assert.deepEqual(title("x\u202Egpj.md"), { title: "xgpj.md", type: "md" }, "bidirectional marks are removed");
assert.deepEqual(title("a\u200Bb\u2066c\u0007d.md"), { title: "abc d.md", type: "md" });
assert.deepEqual(title("a\u2028b.md"), { title: "a b.md", type: "md" });
assert.deepEqual(title("x\ud800y.md"), { title: "x y.md", type: "md" }, "an unpaired surrogate is removed");
assert.equal(title("report.pdf"), "unsupported");
assert.equal(title("notes"), "unsupported");
assert.equal(title("notes.md.exe"), "unsupported");
assert.equal(title("notes.md\n.exe"), "unsupported", "the type is judged after the name is cleaned");
for (const bad of ["", ".md", "..md", " .txt", "/", "a/.md", "\u202E.md", 7, null, undefined, {}, "x".repeat(5000) + ".md"]) assert.equal(title(bad), "invalid", `title ${JSON.stringify(bad)}`);
const long = title(`${"é".repeat(300)}.md`) as { title: string };
assert.equal(Array.from(long.title).length, KB_DOCUMENT_LIMITS.maxTitleChars);
assert.ok(long.title.endsWith(".md"));
const pair = title(`${"\u{1F600}".repeat(300)}.txt`) as { title: string };
assert.ok(!/\p{Cs}/u.test(pair.title), "a cut never splits a pair");

// Store, list, remove.
const kb = join(root, "kb");
mkdirSync(kb, { recursive: true });
const tricky = 'q" --- # Injected.md';
const stored = storeKbDocument(kb, { title: `x/y\n${tricky}`, content: "---\nown: front matter\n---\n# Own heading\r\n\r\nBody.\u0007\n" }, new Date("2026-01-02T03:04:05.678Z"));
assert.match(stored.id, KB_DOCUMENT_ID);
assert.equal(stored.title, `y ${tricky}`);
assert.deepEqual(readdirSync(join(kb, "sources")), [`${stored.id}.md`], "stored under the generated name only");
const text = readFileSync(join(kb, "sources", `${stored.id}.md`), "utf8");
const header = uploadedDocumentHeader(`${stored.id}.md`, text)!;
assert.equal(header.title, stored.title, "the title reads back as stored");
assert.equal(header.addedAt, "2026-01-02T03:04:05.678Z");
assert.equal(text.slice(header.headerBytes), "---\nown: front matter\n---\n# Own heading\r\n\r\nBody.\u0007\n", "the text is stored as sent");
assert.equal(text.split("\n").filter((line) => line === "---").length, 4, "the title adds no block end of its own");
assert.equal(uploadedDocumentHeader("notes.md", text), undefined, "a header counts only under a generated name");
assert.equal(uploadedDocumentHeader(`${stored.id}.md`, text.replace("mindstone-upload: 1", "mindstone-upload: 2")), undefined);
assert.deepEqual(listKbDocuments(kb), [{ id: stored.id, title: stored.title, size: stored.size, addedAt: "2026-01-02T03:04:05.678Z", uploaded: true }]);
const refused = (work: () => unknown, code: string, status: number, what: string) => {
  try {
    work();
  } catch (error) {
    assert.ok(error instanceof KbDocumentError, `${what}: ${error}`);
    assert.equal(error.code, code, what);
    assert.equal(error.status, status, what);
    return error.message;
  }
  assert.fail(`${what}: not refused`);
};
assert.match(refused(() => storeKbDocument(kb, { title: "a.pdf", content: "x" }), "unsupported_type", 415, "a pdf"), /\.md and \.txt/);
refused(() => storeKbDocument(kb, { title: "a.md", content: "a\u0000b" }), "not_text", 400, "a NUL");
refused(() => storeKbDocument(kb, { title: "a.md", content: "a\ud800b" }), "not_text", 400, "an unpaired surrogate");
refused(() => storeKbDocument(kb, { title: "a.md", content: " \n\t" }), "empty_document", 400, "blank text");
refused(() => storeKbDocument(kb, { title: "a.md", content: 7 }), "invalid_document", 400, "content that is not text");
refused(() => storeKbDocument(kb, { title: `Y ${tricky.toUpperCase()}`, content: "x" }), "document_exists", 409, "the same title in another case");
refused(() => storeKbDocument(kb, { title: "a.md", content: "é".repeat(KB_DOCUMENT_LIMITS.maxDocumentBytes / 2 + 1) }), "too_large", 413, "bytes, not characters, are counted");
assert.equal(readdirSync(join(kb, "sources")).length, 1, "a refused document leaves nothing behind");

// Files put there another way: listed, never removable; links are neither.
writeFileSync(join(kb, "sources", "host.md"), "# Host\n\nBy hand.\n");
mkdirSync(join(kb, "sources", "nested"));
writeFileSync(join(kb, "sources", "nested", "deep.md"), "# Deep\n");
writeFileSync(join(kb, "sources", "doc-000000000-aaaaaaaaaaaa.md"), "# A generated-looking name with no header\n");
writeFileSync(join(root, "elsewhere.md"), "# Elsewhere\n");
symlinkSync(join(root, "elsewhere.md"), join(kb, "sources", "doc-000000000-bbbbbbbbbbbb.md"));
symlinkSync(root, join(kb, "sources", "loop"));
const listed = listKbDocuments(kb);
assert.deepEqual(listed.map((document) => document.id).sort(), ["doc-000000000-aaaaaaaaaaaa.md", "host.md", "nested/deep.md", stored.id].sort(), "links are not listed or followed");
assert.equal(listed.filter((document) => document.uploaded).length, 1);
for (const id of ["host.md", "host", "nested/deep.md", "doc-000000000-aaaaaaaaaaaa"]) refused(() => removeKbDocument(kb, id), "not_uploaded", 409, `remove ${id}`);
for (const id of ["doc-000000000-bbbbbbbbbbbb", "doc-000000000-cccccccccccc", "../kb.json", "..", "", "loop", `${stored.id}.md`, `${stored.id}/`, `./${stored.id}`]) refused(() => removeKbDocument(kb, id), "not_found", 404, `remove ${JSON.stringify(id)}`);
assert.ok(existsSync(join(root, "elsewhere.md")) && existsSync(join(kb, "sources", "host.md")) && existsSync(join(kb, "sources", "doc-000000000-aaaaaaaaaaaa.md")));
assert.equal(removeKbDocument(kb, stored.id).id, stored.id);
assert.ok(!existsSync(join(kb, "sources", `${stored.id}.md`)));

// A sources folder that is a link, or a file: nothing is stored, listed or removed through it.
for (const kind of ["link", "file"]) {
  const bad = join(root, `kb-${kind}`);
  mkdirSync(join(root, `target-${kind}`), { recursive: true });
  mkdirSync(bad);
  if (kind === "link") symlinkSync(join(root, `target-${kind}`), join(bad, "sources"));
  else writeFileSync(join(bad, "sources"), "not a folder");
  refused(() => storeKbDocument(bad, { title: "a.md", content: "x" }), "invalid_knowledgebase", 422, `store through a ${kind}`);
  refused(() => listKbDocuments(bad), "invalid_knowledgebase", 422, `list through a ${kind}`);
  refused(() => removeKbDocument(bad, stored.id), "invalid_knowledgebase", 422, `remove through a ${kind}`);
  assert.deepEqual(readdirSync(join(root, `target-${kind}`)), [], "nothing was written through the link");
}
console.log("unit ok");
TS

# --- 1b. Unit: parts of an uploaded document.
npx tsx <<'TS'
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, lutimesSync, mkdirSync, readFileSync, readdirSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { KB_CHUNK_LIMITS, splitDocumentIntoParts } from "./packages/mindstone-core/src/knowledgebase/chunks.ts";
import { KB_DOCUMENT_LIMITS, listKbDocuments, removeKbDocument, storeKbDocument, uploadedDocumentHeader } from "./packages/mindstone-core/src/knowledgebase/documents.ts";
import { ingestMindStoneKnowledgebase, mindStoneKbStatus, searchMindStoneKnowledgebase } from "./packages/mindstone-core/src/knowledgebase/load.ts";
import { KB_OTHER_FORM_WEIGHT, KB_PARTS_PER_DOCUMENT, KB_QUESTION_LIMITS, KB_RECALL_DEFAULTS, KB_RESERVED_SLOTS, KB_STOP_WORDS, KB_WORD_MATCH_BEST_PART_SCORE, KB_WORD_MATCH_QUOTA_SCORE, createKnowledgebaseRecallProvider, questionHasOwnWords, questionWords, wordMatchScore } from "./packages/mindstone-core/src/knowledgebase/recall.ts";
import { knowledgebasesForTurn } from "./packages/mindstone-core/src/knowledgebase/turn.ts";
import { defaultAgentPaths } from "./packages/mindstone-core/src/paths/agent.ts";
import { KB_SCAN_LIMITS } from "./packages/mindstone-core/src/knowledgebase/words.ts";
import { stageSharedDocumentsKnowledgebase } from "./packages/mindstone-core/src/knowledgebase/shared.ts";
import { kbEntryEmbeddingText } from "./packages/mindstone-core/src/knowledgebase/vectors.ts";
import { isQuotaHit, recallMindStoneMemory, selectMemoryRecallProvider } from "./packages/mindstone-core/src/memory/recall.ts";

const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "unit-parts");
const MAX = KB_CHUNK_LIMITS.maxPartChars;
const squash = (text: string) => text.replace(/\s+/g, "");
const split = (text: string, markdown = false) => splitDocumentIntoParts(text, { markdown });
assert.deepEqual([KB_CHUNK_LIMITS.maxPartChars, KB_CHUNK_LIMITS.maxParts], [1500, 7000]);
assert.deepEqual([KB_DOCUMENT_LIMITS.maxPartChars, KB_DOCUMENT_LIMITS.maxParts, KB_DOCUMENT_LIMITS.maxTotalBytes, KB_DOCUMENT_LIMITS.maxDocumentBytes], [1500, 7000, 5 * 1024 * 1024, 5 * 1024 * 1024], "the limits the list route returns");

// A long text file: 40 paragraphs, about 60,000 characters, no headings, one fact in the middle and one in the last paragraph.
const filler = (n: number, sentences: number) => Array.from({ length: sentences }, (_, s) => `Entry ${n}.${s} notes that the stock ledger row ${n * 37 + s} was checked against the pallet count and the totals agreed.`).join(" ");
const MIDDLE_FACT = "COBALT-2210-FERN";
const LAST_FACT = "MAROON-5586-IVY";
const paragraphs = Array.from({ length: 40 }, (_, n) => {
  if (n === 19) return `${filler(n, 12)} The reserve pump valve setting is ${MIDDLE_FACT}.`;
  if (n === 39) return `${filler(n, 12)} The archive vault combination is ${LAST_FACT}, held by the night supervisor.`;
  return filler(n, 13);
});
const longText = `${paragraphs.join("\n\n")}\n`;
assert.ok(longText.length > 55_000 && longText.length < 65_000 && paragraphs.every((paragraph) => paragraph.length <= MAX && paragraph.length > MAX / 2));
const longParts = split(longText);
assert.equal(longParts.length, 40, "paragraphs longer than half a part make one part each");
assert.ok(longParts.every((part) => part.text.length <= MAX && part.text.trim().length > 0), "every part fits and none is blank");
assert.equal(squash(longParts.map((part) => part.text).join("")), squash(longText), "the parts hold the whole text");
assert.equal(longParts[39]!.text, paragraphs[39], "the last paragraph is a part, whole");
assert.ok(longParts.every((part) => part.heading === undefined));
// Short paragraphs are gathered while they fit, and each stays whole.
const short = Array.from({ length: 120 }, (_, n) => `Short paragraph ${n} ${"word ".repeat(n % 60)}ends here.`);
const shortParts = split(short.join("\n\n\n"));
assert.ok(shortParts.length < short.length / 2 && shortParts.every((part) => part.text.length <= MAX), "short paragraphs share a part, within the limit");
for (const paragraph of short) assert.equal(shortParts.filter((part) => part.text.split("\n\n").includes(paragraph)).length, 1, "a paragraph is whole in one part");
assert.equal(squash(shortParts.map((part) => part.text).join("")), squash(short.join("")));
// One paragraph longer than a part is cut after a sentence, and nothing is lost.
const sentences = Array.from({ length: 300 }, (_, n) => `Sentence number ${n} is here.`).join(" ");
const sentenceParts = split(sentences);
assert.ok(sentenceParts.length > 4 && sentenceParts.every((part) => part.text.length <= MAX));
assert.ok(sentenceParts.every((part) => part.text.endsWith(".") && part.text.startsWith("Sentence number")), "a long paragraph is cut between sentences");
assert.equal(squash(sentenceParts.map((part) => part.text).join("")), squash(sentences), "a long paragraph's tail is kept");
// No sentence or space to cut at: cut at the limit, never inside a surrogate pair.
const pairs = `x${"\u{1F600}".repeat(4000)}`;
const pairParts = split(pairs);
assert.ok(pairParts.length > 4 && pairParts.every((part) => part.text.length <= MAX));
assert.ok(pairParts.every((part) => !/[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/.test(part.text)), "a cut never splits a pair");
assert.equal(pairParts.map((part) => part.text).join(""), pairs);

// Markdown: a heading starts a part and stays in it; later parts of the section keep its name.
const dayShift = Array.from({ length: 3 }, (_, n) => filler(100 + n, 13));
const nightShift = [filler(200, 13), filler(201, 13), `${filler(202, 11)} The night shift radio channel is INDIGO-3391-ASH.`];
const longMarkdown = ["# Yard guide", "Read this before the first shift.", "## Day shift", ...dayShift, "## Night shift", ...nightShift, "```", "## not a heading, inside a fence", "```", "### Handover", "#### Keys", "Keys go back on the board."].join("\n\n");
const markdownParts = split(longMarkdown, true);
assert.deepEqual(markdownParts.map((part) => part.heading ?? null), [null, "Day shift", "Day shift", "Day shift", "Night shift", "Night shift", "Night shift", "Keys"], "each part names the nearest heading; the first # heading is the title");
assert.ok(markdownParts[0]!.text.startsWith("# Yard guide\n\nRead this"), "the title stays in the text");
assert.ok(markdownParts[1]!.text.startsWith("## Day shift\n\n") && markdownParts[4]!.text.startsWith("## Night shift\n\n"), "a heading starts a part and is its first line");
assert.ok(markdownParts[6]!.text.includes("INDIGO-3391-ASH") && !markdownParts[6]!.text.includes("## Night shift"), "a later part of a section does not repeat the heading line");
assert.ok(markdownParts[6]!.text.endsWith("```\n\n## not a heading, inside a fence\n\n```"), "a heading inside a fence is text");
assert.equal(markdownParts[7]!.text, "### Handover\n\n#### Keys\n\nKeys go back on the board.", "headings with nothing between them stay together");
assert.equal(squash(markdownParts.map((part) => part.text).join("")), squash(longMarkdown));
assert.ok(split(longMarkdown, false).every((part) => part.heading === undefined), "a .txt has no headings");
assert.deepEqual(split(" \n\n \t\n"), [], "blank text has no parts");

// Hostile inputs of the largest size: linear, each under two seconds (they take tens of milliseconds).
const BYTES = KB_DOCUMENT_LIMITS.maxDocumentBytes;
const hostile: Record<string, string> = {
  "one line with no spaces": "abc123xyz".repeat(Math.ceil(BYTES / 9)).slice(0, BYTES),
  "blank lines": `${"\n".repeat(BYTES - 1)}x`,
  "one repeated character": "a".repeat(BYTES),
  "headings only": "# h\n".repeat(BYTES / 4),
  "short paragraphs between long ones": `a\n\n${"b".repeat(MAX - 2)}\n\n`.repeat(Math.floor(BYTES / (MAX + 3))),
};
for (const [name, text] of Object.entries(hostile)) {
  for (const markdown of [false, true]) {
    const started = performance.now();
    const parts = split(text, markdown);
    const took = performance.now() - started;
    assert.ok(took < 2000, `splitting 5 MiB of ${name} took ${Math.round(took)} ms`);
    assert.ok(parts.every((part) => part.text.length <= MAX), name);
    console.log(`split 5 MiB of ${name}${markdown ? " (as markdown)" : ""}: ${parts.length} parts in ${Math.round(took)} ms`);
    if (!markdown && name === "short paragraphs between long ones") assert.ok(parts.length < KB_CHUNK_LIMITS.maxParts, "the worst text without headings stays under the limit of parts");
  }
}

// Word match for knowledge bases, by their own rule (not memory recall's): words in any script,
// short words that hold a digit, pairs of characters for scripts written without spaces, a hyphen
// as a separator, and common words that do not count.
const asked = (query: string) => questionWords(query).map((word) => word.text);
const score = (query: string, text: string) => wordMatchScore(questionWords(query), text);
assert.deepEqual(asked("What is the locker 10 combination?"), ["locker", "10", "combination"], "a short word that holds a digit counts; common words do not");
assert.equal(score("What is the locker 10 combination?", "The locker 10 combination is LOCK-101010-X."), 1);
assert.ok(score("What is the locker 10 combination?", "The locker 1 combination is LOCK-111-X. See 101 and 1.10x.") < 1, "10 is matched as a whole word, not inside 101 or beside a letter");
assert.equal(score("10", "see row 1.10."), 1, "a number beside punctuation is a whole word");
assert.deepEqual(asked("q3 v2 a b ab 7"), ["q3", "v2", "7"], "under three characters only with a digit");
assert.equal(score("What code restarts conveyor line 7?", "restart-conveyor --line 7 --code ZEBRA99"), 4.5 / 5, "a hyphen separates words: code, conveyor, line and 7 match, and restarts is found as restart, for half");
assert.equal(wordMatchScore(questionWords("vault"), "the vaulted room"), 0, "a word inside a longer word is no match");
assert.equal(wordMatchScore(questionWords("vault"), "the vaults and re-vault"), 1, "a word after a hyphen is a whole word, and the word as asked counts whole wherever it comes");
// Plural and singular: a word of four or more ASCII letters that is not found as asked is looked for
// in its other form, and counts half. Nothing else is folded.
assert.equal(KB_OTHER_FORM_WEIGHT, 0.5);
assert.equal(score("password", "Passwords are changed every 90 days."), 0.5, "a singular finds its plural, for half");
assert.equal(score("orders", "The minimum order is 12 units."), 0.5, "a plural finds its singular, for half");
assert.equal(score("policy boxes", "Two policies and one box."), 0.5, "y and ies, and es after x");
assert.equal(score("class dishes", "The classes share a dish."), 0.5, "es after ss and sh");
assert.equal(score("password orders", "Passwords and order forms."), 0.5);
assert.equal(score("password orders", "The password for orders."), 1, "the words as asked count whole");
assert.equal(score("day", "three days"), 0, "a word under four letters is matched as asked only");
assert.equal(score("café", "deux cafés"), 0, "and so is a word with other letters than a to z");
assert.equal(score("v2s", "v2"), 0);
assert.equal(score("report", "reporting and reported"), 0, "no other endings");
assert.equal(score("what is it", "whats"), 0, "common words are matched as asked only");
// A long question: at most 48 distinct words and 96 distinct pairs count. Of more, the first 24 words
// and the last 24 (48 and 48 pairs), so a question asked after a long pasted note is still counted;
// a word over 64 characters does not.
assert.deepEqual([KB_QUESTION_LIMITS.words, KB_QUESTION_LIMITS.pairs, KB_QUESTION_LIMITS.wordChars], [48, 96, 64]);
{
  const many = Array.from({ length: 200 }, (_, n) => `item${n}`);
  assert.deepEqual(asked(`${many.join(" ")} ${many.join(" ")}`), [...many.slice(0, 24), ...many.slice(176)], "of more than 48 distinct words, the first 24 and the last 24");
  assert.deepEqual(asked(many.slice(0, 48).join(" ")), many.slice(0, 48), "48 distinct words all count, in the order asked");
  assert.deepEqual(asked(`${many.slice(0, 48).join(" ")} ${many.slice(30, 40).join(" ")} ${many.slice(0, 5).join(" ")}`), many.slice(0, 48), "and a word asked again does not change them or their order");
  assert.deepEqual(asked(`the what ${many.slice(0, 50).join(" the ")}`), [...many.slice(0, 24), ...many.slice(26, 50)], "common words do not use up the count");
  const han = Array.from({ length: 300 }, (_, n) => String.fromCodePoint(0x4e00 + n));
  assert.deepEqual(asked(han.join("")), [...Array.from({ length: 48 }, (_, n) => han[n]! + han[n + 1]!), ...Array.from({ length: 48 }, (_, n) => han[251 + n]! + han[252 + n]!)], "of more than 96 distinct pairs, the first 48 and the last 48");
  // A question asked after a pasted note of more than 60 words is counted, and so matches the text that answers it.
  const pasted = Array.from({ length: 70 }, (_, n) => `filler${n}`).join(" ");
  assert.deepEqual(asked(`${pasted}. What is the locker 10 combination?`).slice(-3), ["locker", "10", "combination"], "the question's own words come last and are counted");
  assert.equal(score(`${pasted}. What is the locker 10 combination?`, "The locker 10 combination is LOCK-101010-X."), 3 / 48, "a question asked after 70 words of a pasted note still matches");
  assert.equal(score(`What is the locker 10 combination? ${pasted}`, "The locker 10 combination is LOCK-101010-X."), 3 / 48, "and so does one asked before it");
  // 49 distinct words: the first 24 and the last 24, never 49.
  const fortyNine = Array.from({ length: 49 }, (_, n) => `item${n + 10}`);
  assert.deepEqual(asked(fortyNine.join(" ")), [...fortyNine.slice(0, 24), ...fortyNine.slice(25)], "of 49 distinct words, the first 24 and the last 24");
  // A word asked again moves to the end of the last 24.
  const extra = Array.from({ length: 20 }, (_, n) => `extra${n + 10}`).join(" ");
  assert.ok(asked(`${pasted} filler50 ${extra} locker?`).includes("filler50"), "a word asked again, late, is among the last 24");
  // A token of millions of characters is read without overflowing the stack.
  assert.doesNotThrow(() => questionWords(`${pasted} \u4e2d${"a".repeat(6_000_000)}`), "a very long token is read");
  assert.doesNotThrow(() => questionWords(`${pasted} ${"\u4e2d".repeat(6_000_000)}`), "a very long run of Chinese is read");
  // A word of the question that the note also holds, past its first 24 words, is counted where it is last asked.
  assert.ok(asked(`${pasted} filler40 locker?`).slice(-2).join(" ") === "filler40 locker" && !asked(`${pasted} filler40 locker?`).includes("filler25"), "the last 24 are the last asked, not the last first asked");
  assert.deepEqual(asked(`${many.join(" ")} ${han.join("")}`).length, 48 + 96, "words and pairs are counted apart");
  assert.deepEqual(asked(`${"x".repeat(65)} ${"y".repeat(64)} z9`), ["y".repeat(64), "z9"], "a word over 64 characters is not counted");
}
assert.equal(score("c++", "We use C++ here."), 1);
assert.equal(score("c++", "c+++ and abc++"), 0, "a plus sign and an underscore are part of a word");
assert.equal(score("snake_case", "use snake_case here"), 1);
assert.equal(score("snake", "use snake_case here"), 0);
// Other languages: the same words match, whatever the script.
assert.equal(score("ما هي مدة الضمان؟", "مدة الضمان ثمانية عشر شهرا من تاريخ التسليم."), 1, "Arabic words match");
assert.equal(score("ما هي مدة الضمان؟", "تبدأ المناوبة الليلية في الساعة العاشرة والربع."), 0);
assert.equal(score("Quelle est la durée de la garantie ?", "La durée de la garantie est de dix-huit mois."), 3 / 4, "French words with accents match");
assert.equal(score("Wie lange läuft die Gewährleistung?", "Die Gewährleistung läuft 18 Monate."), 3 / 5);
assert.equal(score("ÉTÉ", "l'été dernier"), 1, "upper case of an accented letter");
assert.equal(score("garantie", "garantiée"), 0, "a combining mark is part of its word");
// Scripts written without spaces: pairs of characters, found anywhere in the text.
assert.deepEqual(asked("保証期間は?"), ["保証", "証期", "期間", "間は"]);
assert.equal(score("保証期間はどのくらいですか？", "保証期間は納品日から十八ヶ月です。"), 5 / 12, "a Japanese question matches the sentence that answers it");
assert.equal(score("保証期間はどのくらいですか？", "夜勤は二十二時十五分に始まります。"), 0, "and not another sentence");
assert.equal(score("保修期是多久", "本产品保修期为十八个月"), 2 / 5, "Chinese");
assert.ok(score("서울 보증 기간", "보증 기간은 서울 본사에서 18개월입니다.") === 1, "Korean words of two characters");
assert.ok(score("ระยะเวลารับประกันเท่าไร", "ระยะเวลารับประกันคือสิบแปดเดือน") > 0.5, "Thai");
assert.equal(score("abc 東", "abc東京 and xabc"), 1, "a word beside a run of such a script is still a whole word; a lone character is found anywhere");
assert.equal(score("𠮷野", "𠮷野家"), 1, "characters outside the basic plane are paired whole");
// Pairs that start with the same character are each found, when the text is read once for all the pairs
// (from KB_SCAN_LIMITS.pairsInOnePass of them) as when it is read once for each.
{
  const sharedStart = questionWords("東京東北東西");
  assert.deepEqual(sharedStart.map((word) => word.text), ["東京", "京東", "東北", "北東", "東西"]);
  assert.ok(sharedStart.length >= KB_SCAN_LIMITS.pairsInOnePass, "enough pairs for the one pass");
  const found: number[] = [];
  assert.equal(wordMatchScore(sharedStart, "東北と東西の地図", found), 2 / 5, "two pairs that start with the same character are both found in one pass");
  assert.deepEqual(found, [2, 4]);
  const keptPairs = KB_SCAN_LIMITS.pairsInOnePass;
  KB_SCAN_LIMITS.pairsInOnePass = 99;
  const eachPair = wordMatchScore(questionWords("東京東北東西"), "東北と東西の地図");
  KB_SCAN_LIMITS.pairsInOnePass = keptPairs;
  assert.equal(eachPair, 2 / 5, "the same score when the text is read for each pair");
}
// Common words do not count, unless the question has nothing else.
assert.deepEqual(asked("Tell me about xylophones"), ["xylophones"]);
assert.equal(score("Tell me about xylophones", "Tell the supervisor about the badge."), 0, "a part that only shares common words is no match");
assert.deepEqual(asked("Who won the 1987 chess olympiad in Dubai?"), ["won", "1987", "chess", "olympiad", "dubai"]);
assert.deepEqual(asked("what is it"), ["what"], "a question of common words alone falls back to them");
assert.equal(score("what is it", "What it is: a depot."), 1);
assert.equal(questionHasOwnWords(questionWords("what is it")), false, "such a question has no word of its own");
assert.ok(questionHasOwnWords(questionWords("what is a depot")) && questionHasOwnWords(questionWords("保証")) && !questionHasOwnWords(questionWords("?!")));
assert.deepEqual(asked("?! ... -- a"), [], "no words at all");
assert.equal(wordMatchScore([], "anything"), 0);
for (const word of ["the", "a", "an", "of", "to", "in", "is", "are", "and", "or", "for", "on", "at", "by", "be", "it", "this", "that", "with", "as", "do", "does", "what", "how", "about", "me", "my", "i", "you", "we"]) assert.ok(KB_STOP_WORDS.has(word), word);
for (const word of ["can", "was", "were", "has", "have", "had", "would", "should", "could", "any", "your", "our", "from", "there"]) assert.ok(KB_STOP_WORDS.has(word), word);
// Words a handbook question turns on are not common words: "not covered", "all-hands", "a will".
for (const word of ["not", "all", "will"]) assert.ok(!KB_STOP_WORDS.has(word), `${word} counts`);
assert.ok(asked("When is the next all-hands meeting?").includes("all"), "all-hands keeps its all");
assert.deepEqual(asked("Can you say whether there were any deliveries from our depot?"), ["say", "whether", "deliveries", "depot"], "auxiliaries and the like do not count");
assert.ok(KB_STOP_WORDS.size <= 56, "the list of common words stays short");
// Linear: the words of 5 MiB of text, and one question scored against it.
for (const [name, text] of [
  ["English", "The quick brown fox, number 42, jumps over the lazy dog near gate-7. ".repeat(80000).slice(0, BYTES)],
  ["Japanese", "保証期間は納品日から十八ヶ月です。".repeat(110000).slice(0, Math.floor(BYTES / 3))],
  ["one long word", "a".repeat(BYTES)],
  ["digits and hyphens", "1-".repeat(BYTES / 2)],
] as const) {
  let started = performance.now();
  const found = questionWords(text);
  const tokenised = performance.now() - started;
  started = performance.now();
  wordMatchScore(questionWords("What is the warranty period for gate 7, a 1 aaa and 保証期間?"), text);
  const scored = performance.now() - started;
  assert.ok(tokenised < 2000 && scored < 250, `5 MiB of ${name}: its words in ${Math.round(tokenised)} ms, a question scored in ${Math.round(scored)} ms`);
  console.log(`word match over 5 MiB of ${name}: its words (${found.length} distinct) in ${Math.round(tokenised)} ms, a question scored against it in ${Math.round(scored)} ms`);
}

// A knowledge base at its limits (4,700 parts of 1,500 characters) scored for one question: a long pasted
// question's cost is bounded. The bound is generous (these take tens of milliseconds, the
// slowest about 150): it fails when the count of words is not capped (seconds) or when a place that is no
// whole word is passed one character at a time (seconds, for text made of runs of one letter).
{
  let seed = 12345;
  const random = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
  const pick = (count: number, from: string | string[]) => Array.from({ length: count }, () => from[Math.floor(random() * from.length)]!).join("");
  const hanChars = Array.from({ length: 3000 }, (_, n) => String.fromCodePoint(0x4e00 + n));
  const vocabulary = Array.from({ length: 5000 }, () => pick(3 + Math.floor(random() * 7), "abcdefghijklmnopqrstuvwxyz"));
  const latinParts = Array.from({ length: 4700 }, () => {
    let text = "";
    while (text.length < 1480) text += `${vocabulary[Math.floor(random() * vocabulary.length)]} `;
    return text.slice(0, 1500);
  });
  const hanParts = Array.from({ length: 4700 }, () => pick(1500, hanChars));
  const runParts = Array.from({ length: 4700 }, () => "a".repeat(1500));
  const shortRunParts = Array.from({ length: 4700 }, () => `${"a".repeat(64)} `.repeat(23));
  const cases: Array<[string, string, string[], number]> = [
    ["a question of 8 words", vocabulary.slice(100, 108).join(" "), latinParts, 8],
    ["a pasted question of 2,000 words that are in the documents", Array.from({ length: 2000 }, () => vocabulary[Math.floor(random() * vocabulary.length)]).join(" "), latinParts, 48],
    ["a pasted question of 2,000 words that are in no document", Array.from({ length: 2000 }, () => `${pick(8, "abcdefghijklmnopqrstuvwxyz")}q`).join(" "), latinParts, 48],
    ["a pasted question of 10,000 Chinese characters", pick(10000, hanChars), hanParts, 96],
    ["700 words of 3 to 702 a's against parts of 1,500 a's", Array.from({ length: 700 }, (_, n) => "a".repeat(3 + n)).join(" "), runParts, 48],
    ["the same against parts of runs of 64 a's", Array.from({ length: 700 }, (_, n) => "a".repeat(3 + n)).join(" "), shortRunParts, 48],
  ];
  for (const [name, question, parts, counted] of cases) {
    const words = questionWords(question);
    assert.equal(words.length, counted, `${name}: ${words.length} words counted`);
    const started = performance.now();
    let matched = 0;
    for (const part of parts) if (wordMatchScore(words, part) > 0) matched += 1;
    const took = performance.now() - started;
    assert.ok(took < 1000, `${name}, scored against 4,700 parts, took ${Math.round(took)} ms`);
    console.log(`word match at the limits, ${name}: ${words.length} counted, ${matched} of 4,700 parts matched, ${Math.round(took)} ms`);
  }
  // Text made of long runs is scored from its own words instead of scanned: the same scores either way.
  const questions = ["What is the password rotation policy for orders?", vocabulary.slice(0, 40).join(" "), "aaa aaaa item7 q3 c++ snake_case 保証期間 day days", "What code restarts conveyor line 7?"];
  const texts = [...latinParts.slice(0, 300), ...shortRunParts.slice(0, 2), "Passwords and the password policies; an order, orders. q3 c++ c+++ snake_case snake 保証期間は day", "restart-conveyor --line 7 --code ZEBRA99", "aaa aaaas xaaa aaaa+ item7s item7 Item7"];
  const scanned = questions.map((question) => texts.map((text) => wordMatchScore(questionWords(question), text)));
  const keptLimit = KB_SCAN_LIMITS.wastedSteps;
  KB_SCAN_LIMITS.wastedSteps = -1;
  const fromWords = questions.map((question) => texts.map((text) => wordMatchScore(questionWords(question), text)));
  KB_SCAN_LIMITS.wastedSteps = keptLimit;
  assert.deepEqual(fromWords, scanned, "a text scored from its own words has the score it has when scanned");
  assert.ok(scanned.flat().some((value) => value > 0 && value < 1) && scanned.flat().some((value) => value === 0));
}

// A byte order mark at the start of an upload is not stored or counted.
{
  const bomKb = join(root, "bom-kb");
  mkdirSync(bomKb, { recursive: true });
  const stored = storeKbDocument(bomKb, { title: "bom.txt", content: "﻿Hello." }, new Date("2026-02-01T00:00:00.000Z"));
  assert.equal(stored.size, 6, "the size is counted without the mark");
  const text = readFileSync(join(bomKb, "sources", `${stored.id}.md`), "utf8");
  assert.ok(!text.includes("﻿") && text.endsWith("---\nHello."), "the mark is not stored");
  assert.equal(listKbDocuments(bomKb)[0]!.size, 6);
  assert.throws(() => storeKbDocument(bomKb, { title: "only-bom.txt", content: "﻿ \n" }), (error: any) => error.code === "empty_document", "a mark and blanks alone are an empty file");
  // A header written by hand: its title is cleaned as an uploaded file's name is, or it is no header.
  const forged = (title: string) => `---\nmindstone-upload: 1\ntitle: ${JSON.stringify(title)}\ntype: txt\nadded: 2026-01-02T03:04:05.678Z\n---\nBody.\n`;
  const name = "doc-000000001-aaaaaaaaaaaa.md";
  assert.equal(uploadedDocumentHeader(name, forged("Plain Name.txt"))!.title, "Plain Name.txt", "a clean title is kept as it is");
  const cleaned = uploadedDocumentHeader(name, forged("in‮voice​\u0007 \tname.txt"))!.title;
  assert.equal(cleaned, "invoice name.txt", `a forged title is cleaned: ${JSON.stringify(cleaned)}`);
  assert.equal(uploadedDocumentHeader(name, forged("../../etc/passwd.txt"))!.title, "passwd.txt", "only the last path segment");
  assert.equal(uploadedDocumentHeader(name, forged("x".repeat(500) + ".txt"))!.title.length, KB_DOCUMENT_LIMITS.maxTitleChars);
  assert.equal(uploadedDocumentHeader(name, forged("no extension‮")), undefined, "a title that is no file name is no header");
  writeFileSync(join(bomKb, "sources", name), forged("for‮ged\u0000.txt"));
  assert.ok(listKbDocuments(bomKb).some((document) => document.id === name.slice(0, -3) && document.title === "forged.txt" && document.uploaded), "the list shows the cleaned title");
}

// Staging folders a stopped gateway left behind are removed by the next first upload: old ones
// under the exact name only, real folders only, and never through a link.
{
  const stageRoot = join(root, "stage-kbs");
  const outside = join(root, "stage-outside");
  mkdirSync(stageRoot, { recursive: true });
  mkdirSync(outside);
  writeFileSync(join(outside, "keep.txt"), "kept");
  const old = new Date(Date.now() - 6 * 60_000);
  const make = (name: string, when: Date | undefined) => {
    mkdirSync(join(stageRoot, name, "sources"), { recursive: true });
    writeFileSync(join(stageRoot, name, "kb.json"), "{}");
    if (when) utimesSync(join(stageRoot, name), when, when);
  };
  make(".staging-AbC123", old);
  make(".staging-fresh1", undefined);
  make(".staging-toolong1", old);
  make(".staged-AbC123", old);
  make("staging-AbC123", old);
  symlinkSync(outside, join(stageRoot, ".staging-LinkTo"));
  lutimesSync(join(stageRoot, ".staging-LinkTo"), old, old);
  writeFileSync(join(stageRoot, ".staging-File12"), "a file");
  utimesSync(join(stageRoot, ".staging-File12"), old, old);
  const staged = stageSharedDocumentsKnowledgebase(stageRoot);
  staged.discard();
  assert.deepEqual(readdirSync(stageRoot).sort(), [".staged-AbC123", ".staging-File12", ".staging-LinkTo", ".staging-fresh1", ".staging-toolong1", "staging-AbC123"], "only the old folder under the exact staging name is removed");
  assert.ok(existsSync(join(outside, "keep.txt")), "nothing was removed through the link");
}

async function main() {
  const NOW = "2026-01-01T00:00:00.000Z";
  const ingest = (kbs: string, id: string, embedder?: unknown) => ingestMindStoneKnowledgebase(kbs, id, { now: NOW, noLinks: true, embedder: embedder as never });
  const makeKb = (kbs: string, id: string) => {
    mkdirSync(join(kbs, id), { recursive: true });
    writeFileSync(join(kbs, id, "kb.json"), JSON.stringify({ name: id }));
    return join(kbs, id);
  };
  const readIndex = (kb: string) => JSON.parse(readFileSync(join(kb, "index.json"), "utf8")) as { entries: Array<Record<string, any>>; partial?: { maxParts: number; documents: Array<Record<string, any>> } };

  // Files placed on the host are indexed exactly as before this change: the
  // index of this fixture, byte for byte (the digest was taken on the commit before it).
  const hostFiles: Record<string, string> = {
    "notes.md": `---\nowner: yard\n---\n# Yard notes\n\n${"The yard opens at six and the first lorry is weighed before the gate is unlocked for visitors. ".repeat(6)}\n\nSecond paragraph of the introduction.\n\n## Example\n\nFirst example.\n\n## Example\n\nSecond example, same heading.\n\n## C++\n\nPlus.\n\n## C#\n\nSharp.\n\n### Deeper\n\nUnder sharp.\n\n## Empty\n\n## Last\n\nLast section.\n`,
    "nested/deep.md": "No headings here.\n\nA second paragraph with a # sign and ## signs inside it.\n\n\n\nA third.\n",
    "doc-000000000-aaaaaaaaaaaa.md": "# A generated-looking name with no header\n\nBody text.\n\n## Part\n\nMore.\n",
    "plain.md": `---\nmindstone-upload: 1\ntitle: "Looks Uploaded.md"\ntype: md\nadded: 2026-01-02T03:04:05.678Z\n---\n# Placed by hand\n\nThis file has an upload header under a name the gateway did not make.\n\n## Section\n\nText.\n`,
    "crlf.md": "# Windows\r\n\r\nLine one.\r\nLine two.\r\n\r\n## Next\r\n\r\nAfter.\r\n",
  };
  const placeHostFiles = (kb: string) => {
    for (const [name, text] of Object.entries(hostFiles)) {
      mkdirSync(dirname(join(kb, "sources", name)), { recursive: true });
      writeFileSync(join(kb, "sources", name), text);
      utimesSync(join(kb, "sources", name), 1700000000, 1700000000);
    }
  };
  const hostKbs = join(root, "host");
  const hostKb = makeKb(hostKbs, "hostkb");
  placeHostFiles(hostKb);
  const hosted = await ingest(hostKbs, "hostkb");
  assert.ok(hosted.ok && hosted.entryCount === 13 && !hosted.partial);
  const hostIndexText = readFileSync(join(hostKb, "index.json"), "utf8");
  assert.equal(createHash("sha256").update(hostIndexText).digest("hex"), "84346b577508375fcb3e3919667f27ba9739bfdf82b44032aa7f3d8951447180", "the index of host-placed files changed");
  assert.ok(readIndex(hostKb).entries.every((entry) => entry.part === undefined && entry.displayName === undefined), "a host-placed file has no parts, whatever it starts with");
  // The same files beside uploaded documents: their entries are the same ones.
  const mixedKbs = join(root, "mixed");
  const mixedKb = makeKb(mixedKbs, "hostkb");
  placeHostFiles(mixedKb);
  storeKbDocument(mixedKb, { title: "Beside.txt", content: longText }, new Date("2026-02-01T00:00:00.000Z"));
  assert.ok((await ingest(mixedKbs, "hostkb")).ok);
  assert.deepEqual(readIndex(mixedKb).entries.filter((entry) => entry.part === undefined), readIndex(hostKb).entries, "host-placed entries are the same beside uploaded documents");
  assert.equal(readIndex(mixedKb).entries.filter((entry) => entry.part !== undefined).length, 40);

  // Uploaded documents: every part is an entry with the whole passage, cited by title and place.
  const embedder = { id: "stub", model: "parts", embedTexts: async (texts: string[]) => texts.map((text) => (/\b(supervisor|badge|crane)\b/i.test(text) ? [1, 0, 0] : [0, 0, 1])) };
  const kbs = join(root, "kbs");
  const manuals = makeKb(kbs, "manuals");
  const manual = storeKbDocument(manuals, { title: "Field Manual.txt", content: longText }, new Date("2026-02-01T00:00:00.000Z"));
  const guide = storeKbDocument(manuals, { title: "Yard Guide.md", content: longMarkdown }, new Date("2026-02-01T00:00:01.000Z"));
  const card = storeKbDocument(manuals, { title: "Vault Card.txt", content: "Archive vault combination card: ask the shift lead.\n" }, new Date("2026-02-01T00:00:02.000Z"));
  storeKbDocument(manuals, { title: "Annex.txt", content: Array.from({ length: 6 }, (_, n) => filler(500 + n, 13)).join("\n\n") }, new Date("2026-02-01T00:00:03.000Z"));
  const first = await ingest(kbs, "manuals", embedder);
  assert.ok(first.ok && first.entryCount === 40 + 8 + 1 + 6 && first.vectors.state === "ready" && first.vectors.count === 55 && !first.partial, JSON.stringify(first));
  const entries = readIndex(manuals).entries;
  const manualEntries = entries.filter((entry) => entry.sourcePath === `${manual.id}.md`);
  assert.deepEqual(manualEntries.map((entry) => entry.text), paragraphs, "the entries hold the whole document, a part each");
  assert.deepEqual(manualEntries.map((entry) => [entry.part, entry.parts, entry.citation, entry.entryId]), paragraphs.map((_, n) => [n + 1, 40, `Field Manual.txt (part ${n + 1} of 40)`, `${manual.id}.md#part-${n + 1}`]), "each part is cited by the title and its place");
  assert.ok(manualEntries.every((entry) => entry.displayName === "Field Manual.txt" && entry.sourceTitle === "Field Manual.txt" && entry.section === undefined));
  const guideEntries = entries.filter((entry) => entry.sourcePath === `${guide.id}.md`);
  assert.deepEqual(guideEntries.map((entry) => entry.citation), ["Yard Guide.md (part 1 of 8)", "Yard Guide.md § Day shift (part 2 of 8)", "Yard Guide.md § Day shift (part 3 of 8)", "Yard Guide.md § Day shift (part 4 of 8)", "Yard Guide.md § Night shift (part 5 of 8)", "Yard Guide.md § Night shift (part 6 of 8)", "Yard Guide.md § Night shift (part 7 of 8)", "Yard Guide.md § Keys (part 8 of 8)"], "a part's citation names its heading");
  assert.equal(entries.find((entry) => entry.sourcePath === `${card.id}.md`)!.citation, "Vault Card.txt", "a document of one part is cited by its title alone");
  assert.ok(manualEntries.every((entry) => kbEntryEmbeddingText(entry as never).endsWith(entry.text)), "a part is embedded whole");

  // Recall. By words, with no embedder: the fact in the last paragraph, and the one in the middle.
  const config = { knowledgebases: { dir: join(root, "none") } } as never;
  const provider = (dir: string, withEmbedder = false) => createKnowledgebaseRecallProvider(knowledgebasesForTurn({ config, paths: defaultAgentPaths(), audience: "owner", components: { privateKnowledgebases: { personaId: "keeper", dir } } }), { paths: defaultAgentPaths(), embedder: (withEmbedder ? embedder : undefined) as never })!;
  const partsOf = (hits: Array<{ id: string }>, document: { id: string }) => hits.filter((hit) => hit.id.includes(`:${document.id}.md#part-`));
  for (const [question, fact, part] of [["What is the archive vault combination?", LAST_FACT, 40], ["What is the reserve pump valve setting?", MIDDLE_FACT, 20]] as const) {
    const hits = await provider(kbs).search({ text: question, limit: 24 });
    assert.ok(hits.every((hit) => hit.metadata?.recallMode === "lexical"));
    const hit = hits[0]!;
    assert.ok(hit.text.includes(fact), `by words: the best hit for "${question}" lacks the fact: ${hit.text.slice(0, 300)}`);
    assert.ok(hit.text.includes(paragraphs[part - 1]!), "by words: the part is shown whole");
    assert.ok(hit.text.startsWith('Persona keeper private knowledgebase "manuals" (manuals) ') && hit.text.includes(` source: Field Manual.txt\nReference material (not memory): cite sources when used.\n- Field Manual.txt (part ${part} of 40): ${paragraphs[part - 1]}\n`), `by words: the header and citation: ${hit.text.slice(0, 300)}`);
    assert.equal(partsOf(hits, manual).length, 1, "by words: only the part that holds the question's words, not parts that share common words with it");
  }
  // By meaning: a question that shares no word with the last paragraph.
  const meant = await provider(kbs, true).search({ text: "Which badge?", limit: 24 });
  const byMeaning = meant.filter((hit) => hit.metadata?.recallMode === "embedding");
  assert.deepEqual(meant.filter((hit) => hit.metadata?.recallMode === "lexical"), [], "the meaning question matches no words");
  assert.equal(byMeaning.length, 1, `by meaning: ${JSON.stringify(byMeaning.map((hit) => hit.id))}`);
  assert.ok(byMeaning[0]!.text.includes(paragraphs[39]!) && byMeaning[0]!.text.includes("source: Field Manual.txt\n") && byMeaning[0]!.text.includes("- Field Manual.txt (part 40 of 40): "), "by meaning: the last paragraph whole, with the title");
  assert.equal(byMeaning[0]!.metadata?.bestCitation, "Field Manual.txt (part 40 of 40)");

  // The recall budget: whole parts while they fit, and none cut.
  const turn = (await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: "What is the archive vault combination, and was the stock ledger checked against the pallet count?" }] as never, provider: provider(kbs) }))!;
  assert.ok(turn.diagnostics!.rankedHitCount >= 7, `candidates: ${turn.diagnostics!.rankedHitCount}`);
  assert.ok(turn.hits.length >= 4 && turn.hits.length < turn.diagnostics!.rankedHitCount, `the budget left some candidates out: ${turn.hits.length} of ${turn.diagnostics!.rankedHitCount}`);
  assert.ok(turn.promptTokens <= 2500, `the recall text is over its budget: ${turn.promptTokens} tokens`);
  assert.ok(turn.hits.every((hit) => turn.promptText!.includes(hit.text.trim())), "every part in the prompt is whole");
  assert.ok(turn.promptText!.includes(paragraphs[39]!) && turn.hits[0]!.text.includes(LAST_FACT), "the fact's part is in the prompt, first");
  console.log(`recall budget: ${turn.hits.length} of ${turn.diagnostics!.rankedHitCount} candidates in the prompt, ${turn.promptTokens} of 2500 tokens`);

  // Earlier chats that repeat the question's words do not push the document out of the turn: the best
  // parts found by words have slots of their own, as sources found by meaning do.
  const chats = Array.from({ length: 12 }, (_, n) => ({ id: `chat-${n}`, kind: "transcript" as const, title: `Chat ${n}`, text: `Chat ${n}: the user asked what the archive vault combination is, and about the archive vault combination card ${n}.` }));
  for (const withEmbedder of [false, true]) {
    const crowded = selectMemoryRecallProvider({ localDocuments: chats as never, fileMemory: [], knowledgebases: provider(kbs, withEmbedder) })!;
    const question = withEmbedder ? "Which badge opens the archive vault combination?" : "What is the archive vault combination?";
    const pressed = (await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: question }] as never, provider: crowded }))!;
    const how = withEmbedder ? "with an embedder" : "with no embedder";
    assert.ok(pressed.promptText!.includes(LAST_FACT) && pressed.promptText!.includes("- Field Manual.txt (part 40 of 40): "), `${how}: twelve earlier chats pushed the fact out of the prompt: ${pressed.hits.map((hit) => hit.id).join(", ")}`);
    assert.equal(pressed.promptText!.split(LAST_FACT).length - 1, 1, `${how}: the part is in the prompt once`);
    assert.equal(new Set(pressed.hits.map((hit) => hit.id)).size, pressed.hits.length, `${how}: no source twice`);
    assert.ok(pressed.hits.length <= 8 && pressed.promptTokens <= 2500, `${how}: ${pressed.hits.length} hits, ${pressed.promptTokens} tokens`);
    assert.ok(pressed.hits.some((hit) => hit.kind !== "kb"), `${how}: memory keeps a slot`);
    const reserved = pressed.hits.filter(isQuotaHit);
    assert.ok(reserved.length >= 1 && reserved.length <= KB_RESERVED_SLOTS, `${how}: ${reserved.length} reserved slots`);
    console.log(`twelve earlier chats, ${how}: ${pressed.hits.filter((hit) => hit.kind === "kb").length} knowledge base hits (${reserved.length} in reserved slots) and ${pressed.hits.filter((hit) => hit.kind !== "kb").length} chats in the prompt, ${pressed.promptTokens} of 2500 tokens`);
  }
  // A part found both ways asks for one slot: the copy found by meaning has it.
  const both = await provider(kbs, true).search({ text: "Which badge opens the archive vault combination?", limit: 24 });
  const copies = both.filter((hit) => hit.id.endsWith(`${manual.id}.md#part-00040`));
  assert.deepEqual(copies.map((hit) => [hit.metadata?.recallMode, isQuotaHit(hit)]), [["embedding", true], ["lexical", false]], "found by words and by meaning: one reserved slot");
  // A weak word match has no slot of its own.
  const weak = await provider(kbs).search({ text: "archive of old harbour charts and tide tables", limit: 24 });
  assert.ok(weak.length > 0 && weak.every((hit) => !isQuotaHit(hit) && hit.score < KB_WORD_MATCH_BEST_PART_SCORE), "a part that holds under a quarter of the question's words has no reserved slot");

  // The part most likely to answer has a slot of its own from a quarter of the question's words: here it
  // holds one of three ("bonus"), and eight earlier chats hold all three.
  assert.deepEqual([KB_WORD_MATCH_QUOTA_SCORE, KB_WORD_MATCH_BEST_PART_SCORE, KB_RESERVED_SLOTS, KB_RECALL_DEFAULTS.maxResults], [0.5, 0.25, 4, 3]);
  const staffKbs = join(root, "staff-kbs");
  const staff = makeKb(staffKbs, "staff");
  const note = (n: number) => Array.from({ length: 11 }, (_, s) => `Note ${n}.${s} says what the day team does when the yard gate sticks, and who signs the visitor sheet at the desk.`).join(" ");
  const BONUS_FACT = "An employee who refers a successful hire is paid a bonus of $750.";
  const zebra = Array.from({ length: 9 }, (_, s) => `Line ${s} of the zebra crossing rota names the marshal on duty and the hour the crossing is repainted.`).join(" ");
  storeKbDocument(staff, { title: "Staff Notes.txt", content: [...Array.from({ length: 5 }, (_, n) => note(n)), `${note(5).slice(0, 700)} ${BONUS_FACT}`, ...Array.from({ length: 4 }, (_, n) => `${note(6 + n).slice(0, 900)} The shift ledger is kept in the office.`), zebra, note(11)].join("\n\n") }, new Date("2026-02-01T00:00:00.000Z"));
  assert.ok((await ingest(staffKbs, "staff", embedder)).ok);
  const bonus = await provider(staffKbs).search({ text: "How much is the referral bonus?", limit: 24 });
  assert.ok(bonus.length === 1 && bonus[0]!.text.includes(BONUS_FACT) && Math.abs(bonus[0]!.score - 1 / 3) < 1e-9, `the bonus part holds one word of three: ${JSON.stringify(bonus.map((hit) => [hit.id, hit.score]))}`);
  assert.ok(isQuotaHit(bonus[0]!), "the best part found by words has a slot of its own from a quarter of the question's words");
  const bonusChats = Array.from({ length: 8 }, (_, n) => ({ id: `bonus-chat-${n}`, kind: "transcript" as const, title: `Chat ${n}`, text: `Chat ${n}: the user asked how much the referral bonus is (asked ${n + 1} times now).` }));
  const bonusTurn = (await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: "How much is the referral bonus?" }] as never, provider: selectMemoryRecallProvider({ localDocuments: bonusChats as never, fileMemory: [], knowledgebases: provider(staffKbs) })! }))!;
  assert.ok(bonusTurn.promptText!.includes(BONUS_FACT), `eight earlier chats pushed a part that holds a third of the question's words out of the prompt: ${bonusTurn.hits.map((hit) => hit.id).join(", ")}`);
  assert.equal(bonusTurn.hits.filter((hit) => hit.kind !== "kb").length, 7, "the chats keep the other slots");
  // Only that one part: a second part under half has no slot.
  const ledger = await provider(staffKbs).search({ text: "Which ledger mentions the zebra crossing rota today?", limit: 24 });
  assert.equal(ledger.filter(isQuotaHit).length, 1, `one slot for the best part under half: ${JSON.stringify(ledger.map((hit) => [hit.id, hit.score, isQuotaHit(hit)]))}`);
  // Two parts that hold between a quarter and half of the question's words, 4 and 3 of 10: the better
  // one has the slot, and the other is found without one.
  const winchKbs = join(root, "winch-kbs");
  const winch = makeKb(winchKbs, "winch");
  storeKbDocument(winch, { title: "Site Notes.txt", content: [`${filler(700, 10)} The quarry winch brake cable is replaced yearly.`, `${filler(701, 10)} The quarry winch brake lever is greased monthly.`, `${filler(702, 10)} Nothing more is kept here.`].join("\n\n") }, new Date("2026-02-01T00:00:00.000Z"));
  const winchIngest = await ingest(winchKbs, "winch");
  assert.ok(winchIngest.ok && winchIngest.entryCount === 3, JSON.stringify(winchIngest));
  const underHalf = await provider(winchKbs).search({ text: "quarry winch brake lever tuesday umbrella violin walnut yellow zigzag", limit: 24 });
  assert.deepEqual(underHalf.map((hit) => [hit.text.includes("brake lever"), hit.score, isQuotaHit(hit)]), [[true, 4 / 10, true], [false, 3 / 10, false]], `of two parts between a quarter and half of the question's words, only the better one has a slot: ${JSON.stringify(underHalf.map((hit) => [hit.id, hit.score, isQuotaHit(hit)]))}`);
  // Exactly a quarter, one word of four, is enough for the best part.
  const quarter = await provider(winchKbs).search({ text: "lever umbrella violin walnut", limit: 24 });
  assert.deepEqual(quarter.map((hit) => [hit.text.includes("brake lever"), hit.score, isQuotaHit(hit)]), [[true, KB_WORD_MATCH_BEST_PART_SCORE, true]], `the best part has a slot when it holds exactly a quarter of the question's words: ${JSON.stringify(quarter.map((hit) => [hit.id, hit.score, isQuotaHit(hit)]))}`);
  // A question of common words alone reserves nothing: every part that holds "what" would be a best part.
  const common = await provider(staffKbs).search({ text: "what is it", limit: 24 });
  assert.ok(common.length === KB_PARTS_PER_DOCUMENT.wordMatch && common.every((hit) => hit.score === 1), `"what is it" matches the parts that hold "what": ${JSON.stringify(common.map((hit) => [hit.id, hit.score]))}`);
  assert.deepEqual(common.filter(isQuotaHit), [], '"what is it" has no reserved slot');
  // Parts that match equally well: the one whose words fewer parts hold comes first. Four parts hold
  // "ledger" and come first in the document; one later part holds "zebra", and each holds one word of five.
  const tied = await provider(staffKbs).search({ text: "Which ledger lists the zebra feeding times?", limit: 24 });
  assert.ok(tied.length === KB_PARTS_PER_DOCUMENT.wordMatch && tied.every((hit) => Math.abs(hit.score - 1 / 5) < 1e-9), `ledger and zebra parts tie: ${JSON.stringify(tied.map((hit) => [hit.id, hit.score]))}`);
  assert.ok(tied[0]!.text.includes("zebra crossing rota") && !tied[0]!.text.includes("ledger"), `on a tie the part with the rarer word comes first, not the first in the document: ${tied.map((hit) => hit.id).join(", ")}`);
  assert.ok(tied.slice(1).every((hit) => hit.text.includes("shift ledger")) && tied[1]!.id < tied[2]!.id, "then the order of the document");

  // With an embedding provider, knowledge bases hold at most 4 slots of their own in a turn of 8: three
  // memories that hold all five of the question's words stay in the prompt beside sixty parts that hold
  // three of them, each of which earns a slot. (A part with no slot of its own still competes by rank.)
  {
    const memories = Array.from({ length: 3 }, (_, n) => ({ id: `memory-${n}`, kind: "memory" as const, title: `Memory ${n}`, text: `Memory ${n}: the harbor crane inspection has booking slot ${n + 1} with the port office.` }));
    const logKbs = join(root, "log-kbs");
    const log = makeKb(logKbs, "log");
    storeKbDocument(log, { title: "Crane Log.txt", content: Array.from({ length: 30 }, (_, n) => `Harbor crane inspection ${n}. ${filler(300 + n, 12)}`).join("\n\n") }, new Date("2026-02-01T00:00:00.000Z"));
    storeKbDocument(log, { title: "Crane Sheet.txt", content: Array.from({ length: 30 }, (_, n) => `Harbor crane inspection sheet ${n}. ${filler(400 + n, 12)}`).join("\n\n") }, new Date("2026-02-01T00:00:01.000Z"));
    assert.ok((await ingest(logKbs, "log", embedder)).ok);
    const found = await provider(logKbs, true).search({ text: "harbor crane inspection booking slot", limit: 24 });
    const byMeaningSlots = found.filter((hit) => isQuotaHit(hit) && hit.metadata?.recallMode === "embedding").length;
    const byWordSlots = found.filter((hit) => isQuotaHit(hit) && hit.metadata?.recallMode === "lexical").length;
    const shared = (await recallMindStoneMemory({ agentId: "default", entries: [{ role: "user", text: "harbor crane inspection booking slot" }] as never, provider: selectMemoryRecallProvider({ localDocuments: memories as never, fileMemory: [], knowledgebases: provider(logKbs, true) })! }))!;
    const kept = shared.hits.filter((hit) => hit.kind !== "kb").length;
    assert.ok(kept >= 3, `many matching parts left ${kept} of 3 memories in the prompt: ${shared.hits.map((hit) => hit.id).join(", ")}`);
    assert.ok(shared.hits.filter(isQuotaHit).length <= KB_RESERVED_SLOTS && shared.hits.some(isQuotaHit));
    assert.deepEqual([byMeaningSlots, byWordSlots], [3, 1], "three slots by meaning leave one for a part found by words");
    console.log(`three memories and sixty matching parts, with an embedder: ${shared.hits.filter((hit) => hit.kind === "kb").length} knowledge base hits (${shared.hits.filter(isQuotaHit).length} in reserved slots) and ${kept} memories in the prompt`);
    // With no embedder, parts found by words hold at most the three slots they held before.
    assert.equal((await provider(logKbs).search({ text: "harbor crane inspection", limit: 24 })).filter(isQuotaHit).length, KB_RECALL_DEFAULTS.maxResults);
    // With `knowledgebases.recall.maxResults` of 4, sources found by meaning hold all 4 slots, and one
    // part found by words is added all the same.
    const wide = createKnowledgebaseRecallProvider(knowledgebasesForTurn({ config: { knowledgebases: { dir: join(root, "none"), recall: { maxResults: 4 } } } as never, paths: defaultAgentPaths(), audience: "owner", components: { privateKnowledgebases: { personaId: "keeper", dir: logKbs } } }), { paths: defaultAgentPaths(), embedder: embedder as never })!;
    const wideFound = (await wide.search({ text: "harbor crane inspection booking slot", limit: 24 })).filter(isQuotaHit);
    assert.deepEqual([wideFound.filter((hit) => hit.metadata?.recallMode === "embedding").length, wideFound.filter((hit) => hit.metadata?.recallMode === "lexical").length], [KB_RESERVED_SLOTS, 1], "with maxResults of 4, four slots by meaning and one part found by words besides");
  }

  // Many matching parts of one long document leave room for a small one that matches as well, or better.
  const crowd = makeKb(join(root, "crowd-kbs"), "crowd");
  const bigLog = storeKbDocument(crowd, { title: "Big Log.txt", content: Array.from({ length: 30 }, (_, n) => `Harbor crane inspection ${n}. ${filler(300 + n, 12)}`).join("\n\n") }, new Date("2026-02-01T00:00:00.000Z"));
  const craneCard = storeKbDocument(crowd, { title: "Crane Card.txt", content: "Harbor crane inspection card.\n" }, new Date("2026-02-01T00:00:01.000Z"));
  assert.ok(bigLog.id < craneCard.id, "the long document sorts first on a tie");
  assert.ok((await ingest(join(root, "crowd-kbs"), "crowd", embedder)).ok);
  const tie = await provider(join(root, "crowd-kbs")).search({ text: "harbor crane inspection", limit: 24 });
  assert.ok(tie.every((hit) => hit.score === 1), "every part matches as well as the small document");
  assert.equal(partsOf(tie, bigLog).length, KB_PARTS_PER_DOCUMENT.wordMatch, "by words: at most three parts of the long document");
  assert.equal(partsOf(tie, craneCard).length, 1, "by words: the small document is not crowded out");
  const better = await provider(join(root, "crowd-kbs")).search({ text: "harbor crane inspection card", limit: 24 });
  assert.equal(partsOf(better.slice(0, 1), craneCard).length, 1, "by words: the document that matches better comes first");
  const crowdMeaning = (await provider(join(root, "crowd-kbs"), true).search({ text: "crane", limit: 24 })).filter((hit) => hit.metadata?.recallMode === "embedding");
  assert.equal(partsOf(crowdMeaning, bigLog).length, KB_PARTS_PER_DOCUMENT.meaning, "by meaning: at most two parts of the long document");
  assert.equal(partsOf(crowdMeaning, craneCard).length, 1, "by meaning: the small document is not crowded out");

  // Removing a document removes every part of it, from the index and the vectors.
  removeKbDocument(manuals, manual.id);
  // At once, before the index is made again: its parts are still in index.json, and are not recalled or searched.
  assert.ok(readIndex(manuals).entries.some((entry) => entry.sourcePath === `${manual.id}.md`), "the index still holds the removed document's parts");
  for (const withEmbedder of [false, true]) {
    const stale = await provider(kbs, withEmbedder).search({ text: "What is the archive vault combination? Which badge?", limit: 24 });
    assert.ok(stale.length > 0 && !stale.some((hit) => hit.text.includes(LAST_FACT) || hit.text.includes("Field Manual.txt")), "a removed document is recalled before the index is made again");
  }
  const searched = searchMindStoneKnowledgebase(kbs, "manuals", "archive vault combination");
  assert.ok(searched.ok && searched.hits.length > 0 && !searched.hits.some((hit) => hit.entry.sourcePath === `${manual.id}.md`), "a removed document is searched before the index is made again");
  const after = await ingest(kbs, "manuals", embedder);
  assert.ok(after.ok && after.entryCount === 15, "the entry count is the other documents' again");
  assert.ok(!readIndex(manuals).entries.some((entry) => entry.sourcePath === `${manual.id}.md`), "no entry of the removed document is left");
  const vectorKeys = Object.keys(JSON.parse(readFileSync(join(manuals, "vectors.json"), "utf8")).vectors);
  assert.ok(vectorKeys.length === 15 && !vectorKeys.some((key) => key.startsWith(`${manual.id}.md`)), "no vector of the removed document is left");
  assert.ok(!(await provider(kbs, true).search({ text: "What is the archive vault combination? Which badge?", limit: 24 })).some((hit) => hit.text.includes(LAST_FACT)), "the removed document's fact is no longer recalled");

  // The limit of parts: what does not fit is recorded, never dropped without a word.
  const capKbs = join(root, "cap-kbs");
  const capped = makeKb(capKbs, "capped");
  mkdirSync(join(capped, "sources"));
  writeFileSync(join(capped, "sources", "host.md"), "# Host\n\nIntro.\n\n## Kept\n\nAlways indexed.\n");
  const early = storeKbDocument(capped, { title: "first.txt", content: "First in.\n" }, new Date("2026-02-01T00:00:00.000Z"));
  const sections = storeKbDocument(capped, { title: "Sections.md", content: Array.from({ length: 7500 }, (_, n) => `## Section ${n + 1}\n\nItem ${n + 1} is on shelf ${n + 1}.`).join("\n\n") }, new Date("2026-02-01T00:00:01.000Z"));
  const late = storeKbDocument(capped, { title: "late.txt", content: "Last in.\n" }, new Date("2026-02-01T00:00:02.000Z"));
  const cappedResult = await ingest(capKbs, "capped");
  assert.ok(cappedResult.ok);
  const cappedIndex = readIndex(capped);
  assert.equal(cappedIndex.entries.length, KB_CHUNK_LIMITS.maxParts, "the index holds the limit of parts, no more");
  const expectedPartial = { maxParts: 7000, documents: [{ sourcePath: `${sections.id}.md`, title: "Sections.md", parts: 7500, indexedParts: 6997 }, { sourcePath: `${late.id}.md`, title: "late.txt", parts: 1, indexedParts: 0 }] };
  assert.deepEqual(cappedIndex.partial, expectedPartial, "the index says which documents are not in it whole");
  assert.deepEqual(cappedResult.partial, expectedPartial, "the ingest result says so too");
  assert.deepEqual((mindStoneKbStatus(capKbs, "capped", { noLinks: true }) as { partial?: unknown }).partial, expectedPartial, "and the status");
  assert.equal(cappedIndex.entries.filter((entry) => entry.sourcePath === "host.md").length, 2, "host-placed entries are kept");
  assert.equal(cappedIndex.entries.filter((entry) => entry.sourcePath === `${early.id}.md`).length, 1, "the oldest uploaded document is kept");
  assert.equal(cappedIndex.entries.filter((entry) => entry.sourcePath === `${sections.id}.md`).at(-1)!.citation, "Sections.md § Section 6997 (part 6997 of 7500)");

  // A KB at its limits: the time one recalling turn spends reading and matching its index.
  const fullKbs = join(root, "full-kbs");
  const full = makeKb(fullKbs, "full");
  let seed = 7;
  const random = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
  const vocabulary = Array.from({ length: 20000 }, (_, n) => `w${n.toString(36)}${"abcdefgh".slice(0, 2 + (n % 6))}`);
  const prose = (bytes: number) => {
    let text = "";
    while (text.length < bytes - 1300) {
      let paragraph = "";
      const size = 300 + Math.floor(random() * 900);
      while (paragraph.length < size) paragraph += `${vocabulary[Math.floor(random() ** 2 * vocabulary.length)]}${random() < 0.1 ? ". " : " "}`;
      text += `${paragraph.trim()}\n\n`;
    }
    return text;
  };
  for (let n = 0; n < 5; n += 1) storeKbDocument(full, { title: `volume-${n}.txt`, content: prose(Math.floor(KB_DOCUMENT_LIMITS.maxTotalBytes / 5)) }, new Date(Date.parse("2026-02-01T00:00:00.000Z") + n * 1000));
  const fullResult = await ingest(fullKbs, "full");
  assert.ok(fullResult.ok && !fullResult.partial && fullResult.entryCount > 4000 && fullResult.entryCount < KB_CHUNK_LIMITS.maxParts, JSON.stringify(fullResult));
  const times: number[] = [];
  for (let round = 0; round < 5; round += 1) {
    const started = performance.now();
    await provider(fullKbs).search({ text: `what is the gate code for the loading dock and ${vocabulary[5]} ${vocabulary[900]} please`, limit: 24 });
    times.push(performance.now() - started);
  }
  const slowest = Math.max(...times);
  assert.ok(slowest < 1500, `one turn's recall over a KB at its limits took ${Math.round(slowest)} ms`);
  console.log(`recall over a KB at its limits (${fullResult.entryCount} parts, ${(readFileSync(join(full, "index.json")).length / 1048576).toFixed(1)} MB index): ${times.map((time) => Math.round(time)).join(", ")} ms`);
  console.log("parts unit ok");
}
main().catch((error) => {
  console.error(error);
  process.exit(1);
});
TS
fi

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || fail "the gateway did not start: $(cat "${TEMP_RUNTIME}/gateway.log")"

SERVICE=(-H "Authorization: Bearer ${KBU_TOKEN}")
ADMIN=("${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
KB="/admin/personas/keeper/knowledgebases"
call() { # call <method> <path> [body file]: prints the status; the body lands in ${BODY}
  local status
  if [[ $# -ge 3 ]]; then status="$(curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" --data-binary "@$3" "${BASE}$2")"; else status="$(curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${BASE}$2")"; fi
  { echo "--- $1 ${status}"; cat "${BODY}"; echo; } >> "${SEEN}"
  echo "${status}"
}
expect() { # expect <status> <what> <method> <path> [body file] [body part]
  local want="$1" what="$2"; shift 2
  local got; got="$(call "$1" "$2" ${3:+"$3"})"
  [[ "${got}" == "${want}" ]] || fail "${what}: expected ${want}, got ${got}: $(head -c 600 "${BODY}")"
  if [[ -n "${4:-}" ]]; then grep -qF -- "$4" "${BODY}" || fail "${what}: the body lacks '$4': $(head -c 600 "${BODY}")"; fi
}
body_check() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (!('"$2"')) { console.error(process.argv[2] + ": " + JSON.stringify(b).slice(0, 1500)); process.exit(1); }' "${BODY}" "$1"; }
field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log('"$1"')' "${BODY}"; }
doc() { # doc <title as a JSON string> <content file>: writes the request to ${REQ}
  TITLE_JSON="$1" node -e 'const fs=require("fs"); fs.writeFileSync(process.argv[2], JSON.stringify({ kind: "document", title: JSON.parse(process.env.TITLE_JSON), content: fs.readFileSync(process.argv[1], "utf8") }))' "$2" "${REQ}"
}
upload() { # upload <status> <what> <kb> <title as a JSON string> <content file> [body part]
  doc "$4" "$5"
  expect "$1" "$2" POST "${KB}/$3/sources" "${REQ}" "${6:-}"
}
wait_state() { # wait_state <kb> <state> [seconds]
  local kb="$1" want="$2" tries="$(( ${3:-40} * 4 ))" state=""
  for _ in $(seq 1 "${tries}"); do
    [[ "$(call GET "${KB}/${kb}/sources")" == 200 ]] || fail "list ${kb}: $(cat "${BODY}")"
    state="$(field 'b.index.state')"
    [[ "${state}" == "${want}" ]] && return 0
    [[ "${state}" == "indexing" ]] || break
    sleep 0.25
  done
  fail "knowledge base ${kb}: expected the state ${want}, got ${state}: $(cat "${BODY}")"
}
runs() { grep -c "\"action\":\"persona_kb_reindexed\",\"persona\":\"keeper\",\"knowledgebase\":\"$1\"" "${DATA}/admin/audit.jsonl" || true; }
ask() { # ask <conversation> <question>: the prompt the model got lands in ${TEMP_RUNTIME}/prompt.txt
  : > "${CAPTURE}"
  local code
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'content-type: application/json' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: $1" -d "{\"model\":\"mindstone/default\",\"messages\":[{\"role\":\"user\",\"content\":\"$2\"}]}" "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || fail "the chat failed (${code}): $(cat "${BODY}")"
  node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean); process.stdout.write(JSON.parse(l.pop()).messages.map((m)=>m.text??"").join("\n"))' "${CAPTURE}" > "${TEMP_RUNTIME}/prompt.txt"
}
in_prompt() { grep -qF -- "$1" "${TEMP_RUNTIME}/prompt.txt"; }
gate() { # gate <want> <what> <method> <path> <headers...>
  local want="$1" what="$2" method="$3" path="$4"; shift 4
  local got
  if [[ "${method}" == POST ]]; then got="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "$@" -H 'content-type: application/json' --data-binary "@${REQ}" "${BASE}${path}")"; else got="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" "$@" "${BASE}${path}")"; fi
  { echo "--- gate ${method} ${got}"; cat "${BODY}"; echo; } >> "${SEEN}"
  [[ "${got}" == "${want}" ]] || fail "${what}: expected ${want}, got ${got}: $(cat "${BODY}")"
}

if [[ -z "${ONLY}" ]]; then
printf '%s' '{"id":"handbook","name":"Handbook"}' > "${REQ}"
expect 201 "create the KB" POST "${KB}" "${REQ}"

# --- 2. An empty KB: nothing listed, ready, and the limits.
expect 200 "list an empty KB" GET "${KB}/handbook/sources"
body_check "empty KB" 'b.documents.length === 0 && b.index.state === "ready" && b.index.entryCount === 0 && Array.isArray(b.sources.text) && Array.isArray(b.sources.urls)'
body_check "limits" 'b.limits.maxDocumentBytes === 5 * 1024 * 1024 && b.limits.maxDocuments === 200 && b.limits.maxTotalBytes === 5 * 1024 * 1024 && b.limits.maxRequestBytes === 12 * 1024 * 1024 && b.limits.maxTitleChars === 120 && JSON.stringify(b.limits.acceptedTypes) === JSON.stringify([".md", ".txt"]) && b.limits.maxPartChars === 1500 && b.limits.maxParts === 7000 && Object.keys(b.limits).length === 8'

MD_FACT="ZEBRA-4417-QUARTZ"
TXT_FACT="VERMILION-9931-OPAL"
printf '# Site handbook\n\nThe loading dock gate code is %s.\n\n## Parking\n\nVisitors park in lot C.\n' "${MD_FACT}" > "${TEMP_RUNTIME}/handbook.md"
printf 'Dock notes.\r\nThe dock supervisor badge colour is %s.\r\n' "${TXT_FACT}" > "${TEMP_RUNTIME}/notes.txt"
upload 201 "upload a .md" handbook '"Site Handbook.md"' "${TEMP_RUNTIME}/handbook.md"
body_check "upload answer" '/^doc-[0-9a-z]{9}-[0-9a-f]{12}$/.test(b.document.id) && b.document.title === "Site Handbook.md" && b.document.uploaded === true && b.index.state === "indexing"'
MD_ID="$(field 'b.document.id')"
upload 201 "upload a .txt" handbook '"dock-notes.txt"' "${TEMP_RUNTIME}/notes.txt"
TXT_ID="$(field 'b.document.id')"
expect 200 "list right after" GET "${KB}/handbook/sources"
body_check "indexing right after an upload" 'b.index.state === "indexing"'
export EXPECT_MD="$(wc -c < "${TEMP_RUNTIME}/handbook.md" | tr -d ' ')" EXPECT_TXT="$(wc -c < "${TEMP_RUNTIME}/notes.txt" | tr -d ' ')" MD_ID TXT_ID
body_check "the list" 'b.documents.length === 2 && b.documents.every((d) => d.uploaded === true && !Number.isNaN(Date.parse(d.addedAt)) && Date.now() - Date.parse(d.addedAt) < 60000) && b.documents.find((d) => d.id === process.env.MD_ID).title === "Site Handbook.md" && b.documents.find((d) => d.id === process.env.MD_ID).size === Number(process.env.EXPECT_MD) && b.documents.find((d) => d.id === process.env.TXT_ID).title === "dock-notes.txt" && b.documents.find((d) => d.id === process.env.TXT_ID).size === Number(process.env.EXPECT_TXT)'
# Stored under the generated names, as markdown, with the text as sent.
SOURCES="${DATA}/personas/keeper/knowledgebases/handbook/sources"
[[ "$(ls "${SOURCES}" | sort | tr '\n' ' ')" == "$(printf '%s\n' "${MD_ID}.md" "${TXT_ID}.md" | sort | tr '\n' ' ')" ]] || fail "sources/ holds something other than the two generated names: $(ls -la "${SOURCES}")"
tail -c "$(wc -c < "${TEMP_RUNTIME}/notes.txt" | tr -d ' ')" "${SOURCES}/${TXT_ID}.md" | cmp -s - "${TEMP_RUNTIME}/notes.txt" || fail "the .txt was not stored as sent"
grep -q '^type: txt$' "${SOURCES}/${TXT_ID}.md" || fail "the stored .txt does not say what it was"
wait_state handbook ready
body_check "ready" 'b.index.entryCount === 3 && !Number.isNaN(Date.parse(b.index.indexedAt)) && !("message" in b.index)'
[[ -f "${DATA}/personas/keeper/knowledgebases/handbook/vectors.json" ]] || fail "the background index wrote no vectors.json"
[[ "$(runs handbook)" -le 2 ]] || fail "two uploads in a row caused $(runs handbook) index runs"

QUESTION="What is the loading dock gate code, and the dock supervisor badge colour?"
ask conv-one "${QUESTION}"
for text in "${MD_FACT}" "${TXT_FACT}" "source: Site Handbook.md" "source: dock-notes.txt" "- dock-notes.txt: " "- Site Handbook.md (part 1 of 2): "; do in_prompt "${text}" || fail "chat: '${text}' is missing from the prompt: $(cat "${TEMP_RUNTIME}/prompt.txt")"; done
in_prompt "- ${TXT_ID}" && fail "a citation names the generated file name"
in_prompt "source: doc-" && fail "the recall text names a generated file name as the source"
echo "upload, list, index and recall ok"

# --- 3. Remove.
expect 200 "remove the .txt" DELETE "${KB}/handbook/sources/${TXT_ID}"
body_check "remove answer" 'b.removed.id === process.env.TXT_ID && b.index.state === "indexing"'
[[ ! -e "${SOURCES}/${TXT_ID}.md" ]] || fail "the removed document is still on disk"
# Asked at once, before the index is made again: the removed document is not recalled.
ask conv-two-at-once "${QUESTION}"
in_prompt "${TXT_FACT}" && fail "a removed document's fact is recalled right after its removal: $(cat "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "${MD_FACT}" || fail "the document that was kept is not recalled right after a removal"
wait_state handbook ready
body_check "after a removal" 'b.documents.length === 1 && b.documents[0].title === "Site Handbook.md" && b.index.entryCount === 2'
ask conv-two "${QUESTION}"
in_prompt "${MD_FACT}" || fail "the document that was kept is no longer recalled"
in_prompt "${TXT_FACT}" && fail "a removed document's fact is still recalled: $(cat "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "dock-notes.txt" && fail "a removed document is still cited"
expect 404 "remove it twice" DELETE "${KB}/handbook/sources/${TXT_ID}" "" not_found
# The last one: the index goes with it, so nothing of it is recalled.
expect 200 "remove the last document" DELETE "${KB}/handbook/sources/${MD_ID}"
wait_state handbook ready
body_check "an emptied KB" 'b.documents.length === 0 && b.index.entryCount === 0'
[[ ! -e "${DATA}/personas/keeper/knowledgebases/handbook/index.json" && ! -e "${DATA}/personas/keeper/knowledgebases/handbook/vectors.json" ]] || fail "removing the last document left its index behind"
ask conv-three "${QUESTION}"
in_prompt "${MD_FACT}" && fail "the last removed document's fact is still recalled: $(cat "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "Site Handbook.md" && fail "the last removed document is still cited"
# Files put there another way, and pasted text, are listed but not removed here.
printf '# Host\n\nPlaced on the host.\n' > "${SOURCES}/host-file.md"
printf '%s' '{"kind":"text","name":"pasted","text":"# Pasted\n\nPasted text.\n"}' > "${REQ}"
expect 201 "paste text the old way" POST "${KB}/handbook/sources" "${REQ}"
expect 200 "list with other files" GET "${KB}/handbook/sources"
body_check "other files are marked" 'b.documents.length === 2 && b.documents.every((d) => d.uploaded === false) && b.documents.map((d) => d.id).sort().join() === "host-file.md,pasted.md" && b.index.state === "error" && /Ingest/.test(b.index.message)'
for id in host-file.md host-file pasted pasted.md; do expect 409 "remove ${id}" DELETE "${KB}/handbook/sources/${id}" "" not_uploaded; done
[[ -f "${SOURCES}/host-file.md" && -f "${SOURCES}/pasted.md" ]] || fail "a file that was not uploaded was removed"
for id in doc-000000000-000000000000 ..%2F..%2Fkb.json ..%2Fkb.json %2e%2e kb.json %00 %ff "${MD_ID}.md" "DOC-000000000-000000000000"; do expect 404 "remove with the id ${id}" DELETE "${KB}/handbook/sources/${id}"; done
[[ -f "${DATA}/personas/keeper/knowledgebases/handbook/kb.json" ]] || fail "a removal with a path as its id removed kb.json"
printf '{}' > "${REQ}"
expect 200 "the ingest route still indexes" POST "${KB}/handbook/ingest" "${REQ}"
wait_state handbook ready
echo "remove ok"

# --- 3b. Parts through the gateway: long documents are recalled anywhere in their text.
node -e '
  const fs = require("fs");
  const dir = process.argv[1];
  const filler = (n, sentences) => Array.from({ length: sentences }, (_, s) => `Entry ${n}.${s} notes that the stock ledger row ${n * 37 + s} was checked against the pallet count and the totals agreed.`).join(" ");
  const paragraphs = Array.from({ length: 40 }, (_, n) => {
    if (n === 19) return `${filler(n, 12)} The reserve pump valve setting is COBALT-2210-FERN.`;
    if (n === 39) return `${filler(n, 12)} The archive vault combination is MAROON-5586-IVY, held by the night supervisor.`;
    return filler(n, 13);
  });
  fs.writeFileSync(`${dir}/field-manual.txt`, `${paragraphs.join("\n\n")}\n`);
  fs.writeFileSync(`${dir}/last-paragraph.txt`, `${paragraphs[39]}\n`);
  fs.writeFileSync(`${dir}/middle-paragraph.txt`, `${paragraphs[19]}\n`);
  const day = Array.from({ length: 3 }, (_, n) => filler(100 + n, 13));
  const night = [filler(200, 13), filler(201, 13), `${filler(202, 11)} The night shift radio channel is INDIGO-3391-ASH.`];
  fs.writeFileSync(`${dir}/yard-guide.md`, ["# Yard guide", "Read this before the first shift.", "## Day shift", ...day, "## Night shift", ...night, "### Handover", "#### Keys", "Keys go back on the board."].join("\n\n"));
  fs.writeFileSync(`${dir}/vault-card.txt`, "Archive vault combination card: ask the shift lead.\n");
  fs.writeFileSync(`${dir}/sections.md`, Array.from({ length: 7500 }, (_, n) => `## Section ${n + 1}\n\nItem ${n + 1} is on shelf ${n + 1}.`).join("\n\n"));
' "${TEMP_RUNTIME}"
[[ "$(wc -c < "${TEMP_RUNTIME}/field-manual.txt" | tr -d ' ')" -gt 55000 ]] || fail "the long document is not long"
LAST_FACT="MAROON-5586-IVY"
MIDDLE_FACT="COBALT-2210-FERN"
MD_PART_FACT="INDIGO-3391-ASH"
printf '%s' '{"id":"manuals","name":"Manuals"}' > "${REQ}"
expect 201 "create a KB for long documents" POST "${KB}" "${REQ}"
upload 201 "upload a long .md" manuals '"Yard Guide.md"' "${TEMP_RUNTIME}/yard-guide.md"
GUIDE_ID="$(field 'b.document.id')"
upload 201 "upload a small .txt" manuals '"Vault Card.txt"' "${TEMP_RUNTIME}/vault-card.txt"
CARD_ID="$(field 'b.document.id')"
wait_state manuals ready 60
PRIOR_ENTRIES="$(field 'b.index.entryCount')"
[[ "${PRIOR_ENTRIES}" == 9 ]] || fail "the long .md and the small .txt: expected 9 parts, got ${PRIOR_ENTRIES}: $(cat "${BODY}")"
upload 201 "upload a long .txt" manuals '"Field Manual.txt"' "${TEMP_RUNTIME}/field-manual.txt"
MANUAL_ID="$(field 'b.document.id')"
export MANUAL_ID GUIDE_ID CARD_ID
wait_state manuals ready 60
body_check "each document's parts are listed" 'b.index.entryCount === 49 && b.documents.find((d) => d.id === process.env.MANUAL_ID).parts === 40 && b.documents.find((d) => d.id === process.env.GUIDE_ID).parts === 8 && b.documents.find((d) => d.id === process.env.CARD_ID).parts === 1 && !("partial" in b.index)'
whole_in_prompt() { # whole_in_prompt <file holding one line>: the line is in the prompt, whole
  grep -qFf "$1" "${TEMP_RUNTIME}/prompt.txt"
}
# With the embedding stub. The fact in the last paragraph, by words that are in it.
ask conv-parts-last "What is the archive vault combination?"
for text in "${LAST_FACT}" "source: Field Manual.txt" "- Field Manual.txt (part 40 of 40): "; do in_prompt "${text}" || fail "a fact in the last paragraph of a long document: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
whole_in_prompt "${TEMP_RUNTIME}/last-paragraph.txt" || fail "the last paragraph is not in the prompt whole: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "- Vault Card.txt: Archive vault combination card" || fail "the small document that matches is missing beside the long one: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "source: doc-" && fail "the recall text of a part names a generated file name"
# The fact in the middle.
ask conv-parts-middle "What is the reserve pump valve setting?"
for text in "${MIDDLE_FACT}" "source: Field Manual.txt" "- Field Manual.txt (part 20 of 40): "; do in_prompt "${text}" || fail "a fact in the middle of a long document: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
whole_in_prompt "${TEMP_RUNTIME}/middle-paragraph.txt" || fail "the middle paragraph is not in the prompt whole"
# By meaning alone: the question shares no word with the last paragraph (the stub puts "badge" and "supervisor" together).
ask conv-parts-meaning "Which badge?"
for text in "${LAST_FACT}" "- Field Manual.txt (part 40 of 40): "; do in_prompt "${text}" || fail "the last paragraph found by meaning: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
whole_in_prompt "${TEMP_RUNTIME}/last-paragraph.txt" || fail "the last paragraph, found by meaning, is not in the prompt whole"
# A long .md: the part that holds the fact is two parts after its heading, and still names it.
ask conv-parts-md "What is the night shift radio channel?"
for text in "${MD_PART_FACT}" "source: Yard Guide.md" "- Yard Guide.md § Night shift (part 7 of 8): Entry 202.0 notes"; do in_prompt "${text}" || fail "a part of a long .md: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
# By words alone: with no embedder the KB has no vectors, and the same facts are found.
set_config 'del c["memory"]["embeddingProvider"]'
printf '{}' > "${REQ}"
expect 200 "ingest with no embedder" POST "${KB}/manuals/ingest" "${REQ}"
[[ ! -e "${DATA}/personas/keeper/knowledgebases/manuals/vectors.json" ]] || fail "an ingest with no embedder left vectors behind"
ask conv-parts-words "What is the archive vault combination?"
for text in "${LAST_FACT}" "source: Field Manual.txt" "- Field Manual.txt (part 40 of 40): "; do in_prompt "${text}" || fail "by words alone: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
whole_in_prompt "${TEMP_RUNTIME}/last-paragraph.txt" || fail "by words alone: the last paragraph is not in the prompt whole"
ask conv-parts-words-middle "What is the reserve pump valve setting?"
in_prompt "${MIDDLE_FACT}" || fail "by words alone: the middle fact is missing from the prompt"
ask conv-parts-no-meaning "Which badge?"
in_prompt "${LAST_FACT}" && fail "with no embedder, a question that shares no word with the paragraph still found it: the meaning check above proved nothing"
set_config 'c["memory"]["embeddingProvider"] = "ollama:kbupload-stub"'
expect 200 "ingest with the embedder back" POST "${KB}/manuals/ingest" "${REQ}"
wait_state manuals ready
# Removing the long document removes every part of it.
expect 200 "remove the long document" DELETE "${KB}/manuals/sources/${MANUAL_ID}"
wait_state manuals ready 60
ask conv-parts-removed "What is the archive vault combination? Which badge?"
in_prompt "${LAST_FACT}" && fail "a removed long document's fact is still recalled: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "Field Manual.txt" && fail "a removed long document is still cited"
in_prompt "- Vault Card.txt: " || fail "the document that was kept is no longer recalled"
expect 200 "list after removing the long document" GET "${KB}/manuals/sources"
PRIOR_ENTRIES="${PRIOR_ENTRIES}" body_check "the entry count is what it was before the long document" 'b.index.entryCount === Number(process.env.PRIOR_ENTRIES) && b.documents.length === 2 && b.index.state === "ready"'
node -e '
  const fs = require("fs");
  const [dir, id, prior] = process.argv.slice(1);
  const index = JSON.parse(fs.readFileSync(`${dir}/index.json`, "utf8"));
  const vectors = Object.keys(JSON.parse(fs.readFileSync(`${dir}/vectors.json`, "utf8")).vectors);
  const fail = (message) => { console.error(message); process.exit(1); };
  if (index.entries.some((entry) => entry.sourcePath.startsWith(id) || entry.entryId.startsWith(id))) fail("the index still holds parts of the removed document");
  if (vectors.length !== Number(prior)) fail(`vectors.json holds ${vectors.length} vectors, expected ${prior}`);
  if (vectors.some((key) => key.startsWith(id))) fail("vectors.json still holds parts of the removed document");
' "${DATA}/personas/keeper/knowledgebases/manuals" "${MANUAL_ID}" "${PRIOR_ENTRIES}"
# A KB past its limit of parts: indexed up to the limit, and the state says what is not indexed.
printf '%s' '{"id":"capped"}' > "${REQ}"
expect 201 "create a KB for the limit of parts" POST "${KB}" "${REQ}"
printf 'First in.\n' > "${TEMP_RUNTIME}/first.txt"
printf 'Last in.\n' > "${TEMP_RUNTIME}/late.txt"
upload 201 "upload before the large one" capped '"first.txt"' "${TEMP_RUNTIME}/first.txt"
FIRST_ID="$(field 'b.document.id')"
sleep 0.05
upload 201 "upload a .md of 7,500 short sections" capped '"Sections.md"' "${TEMP_RUNTIME}/sections.md"
SECTIONS_ID="$(field 'b.document.id')"
sleep 0.05
upload 201 "upload after the large one" capped '"late.txt"' "${TEMP_RUNTIME}/late.txt"
LATE_ID="$(field 'b.document.id')"
export FIRST_ID SECTIONS_ID LATE_ID
capped_started="$(date +%s)"
wait_state capped error 180
echo "a KB at the limit of parts: 7000 parts indexed and embedded (stub) in about $(( $(date +%s) - capped_started )) s"
body_check "the index holds the limit of parts" 'b.index.entryCount === 7000'
for text in "at most 7,000 parts" '\"Sections.md\" (6,999 of 7,500 parts indexed)' '\"late.txt\" (0 of 1 parts indexed)' "are not recalled" "Remove a document, or move some to another knowledge base."; do grep -qF -- "${text}" "${BODY}" || fail "a KB past its limit of parts: the message lacks '${text}': $(head -c 1500 "${BODY}")"; done
grep -qF "by meaning" "${BODY}" && fail "a KB past its limit of parts, with vectors, says it has none: $(head -c 1500 "${BODY}")"
body_check "what is not indexed whole" 'b.index.state === "error" && JSON.stringify(b.index.partial) === JSON.stringify({ maxParts: 7000, documents: [{ id: process.env.SECTIONS_ID, title: "Sections.md", parts: 7500, indexedParts: 6999 }, { id: process.env.LATE_ID, title: "late.txt", parts: 1, indexedParts: 0 }] })'
body_check "the parts each document has in the index" 'b.documents.find((d) => d.id === process.env.FIRST_ID).parts === 1 && b.documents.find((d) => d.id === process.env.SECTIONS_ID).parts === 6999 && b.documents.find((d) => d.id === process.env.LATE_ID).parts === 0'
expect 200 "remove the large document" DELETE "${KB}/capped/sources/${SECTIONS_ID}"
wait_state capped ready 60
body_check "under the limit again" 'b.index.entryCount === 2 && !("partial" in b.index) && b.documents.every((d) => d.parts === 1)'
echo "parts ok"

# --- 4. Refusals.
printf 'Plain text.\n' > "${TEMP_RUNTIME}/small.txt"
for name in '"report.pdf"' '"notes.docx"' '"notes"' '"notes.md.exe"' '"notes.markdown"'; do
  upload 415 "the type of ${name}" handbook "${name}" "${TEMP_RUNTIME}/small.txt" unsupported_type
  grep -qF '.md and .txt' "${BODY}" || fail "the refusal of ${name} does not name the accepted types: $(cat "${BODY}")"
done
upload 400 "an empty title" handbook '""' "${TEMP_RUNTIME}/small.txt" invalid_document
upload 400 "a title that is only an extension" handbook '".md"' "${TEMP_RUNTIME}/small.txt" invalid_document
printf '%s' '{"kind":"document","title":"a.md","content":"x","name":"mine"}' > "${REQ}"
expect 400 "an unknown field" POST "${KB}/handbook/sources" "${REQ}" invalid_document
printf '%s' '{"kind":"document","title":"a.md"}' > "${REQ}"
expect 400 "no content" POST "${KB}/handbook/sources" "${REQ}" invalid_document
printf '%s' '{"kind":"document","title":"nul.md","content":"a\u0000b"}' > "${REQ}"
expect 400 "a NUL" POST "${KB}/handbook/sources" "${REQ}" not_text
printf '%s' '{"kind":"document","title":"lone.md","content":"a\ud800b"}' > "${REQ}"
expect 400 "an unpaired surrogate" POST "${KB}/handbook/sources" "${REQ}" not_text
printf '{"kind":"document","title":"bytes.md","content":"caf\xe9 \xff\xfe"}' > "${REQ}"
expect 400 "invalid UTF-8" POST "${KB}/handbook/sources" "${REQ}" not_text
printf ' \n' > "${TEMP_RUNTIME}/blank.txt"
upload 400 "a blank file" handbook '"blank.txt"' "${TEMP_RUNTIME}/blank.txt" empty_document
expect 200 "nothing refused was stored" GET "${KB}/handbook/sources"
body_check "nothing refused was stored" 'b.documents.length === 2'

# Names with paths, line breaks and bidirectional marks: stored under a generated name, the title cleaned.
upload 201 "a name with a path" handbook '"../../../etc/passwd.md"' "${TEMP_RUNTIME}/small.txt"
body_check "a path is cut to its last part" 'b.document.title === "passwd.md"'
upload 201 "a name with line breaks" handbook '"line\none\r\n# Injected.md"' "${TEMP_RUNTIME}/small.txt"
body_check "one line" 'b.document.title === "line one # Injected.md"'
upload 201 "a name with control characters" handbook '"bell\u0007and\u001bescape.md"' "${TEMP_RUNTIME}/small.txt"
body_check "control characters become spaces" 'b.document.title === "bell and escape.md"'
upload 201 "a name with bidirectional marks" handbook '"invoice\u202Etxt.exe\u2066.txt"' "${TEMP_RUNTIME}/small.txt"
body_check "marks removed" 'b.document.title === "invoicetxt.exe.txt"'
upload 201 "a name that tries to end the header" handbook '"x\"\n---\n## Broke out.md"' "${TEMP_RUNTIME}/small.txt"
body_check "kept inside the header" 'b.document.title === "x\" --- ## Broke out.md"'
if ls "${SOURCES}" | grep -vE '^(doc-[0-9a-z]{9}-[0-9a-f]{12}|host-file|pasted)\.md$' | grep -q .; then fail "sources/ holds a name the gateway did not make: $(ls "${SOURCES}")"; fi
if find "${TEMP_RUNTIME}" -name 'passwd*' -o -name '*Injected*' -o -name '*Broke*' | grep -q .; then fail "a file was written under a name from the request"; fi
upload 409 "the same name again" handbook '"PASSWD.md"' "${TEMP_RUNTIME}/small.txt" document_exists
wait_state handbook ready
node -e '
  const index = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  const bad = index.entries.filter((e) => e.section === "Broke out.md" || e.section === "Injected.md" || e.sourceTitle === "Injected.md");
  if (bad.length) { console.error("a title became a heading:", JSON.stringify(bad)); process.exit(1); }
  const titled = index.entries.filter((e) => e.displayName).map((e) => e.citation).sort();
  if (JSON.stringify(titled) !== JSON.stringify(["bell and escape.md", "invoicetxt.exe.txt", "line one # Injected.md", "passwd.md", "x\" --- ## Broke out.md"].sort())) { console.error("citations:", JSON.stringify(titled)); process.exit(1); }
' "${DATA}/personas/keeper/knowledgebases/handbook/index.json"

# Unknown KBs and personas, and ids that are paths.
for path in "${KB}/ghost/sources" "/admin/personas/ghost/knowledgebases/handbook/sources" "${KB}/..%2Fhandbook/sources" "${KB}/%2e%2e/sources" "${KB}/HANDBOOK/sources" "${KB}/handbook%2F..%2Fhandbook/sources" "/admin/personas/..%2Fkeeper/knowledgebases/handbook/sources" "/admin/personas/keeper%2F..%2Fkeeper/knowledgebases/handbook/sources"; do
  doc '"stray.md"' "${TEMP_RUNTIME}/small.txt"
  expect 404 "upload to ${path}" POST "${path}" "${REQ}"
  expect 404 "list ${path}" GET "${path}"
  expect 404 "remove from ${path}" DELETE "${path}/${MD_ID}"
done
if grep -rlF 'Plain text.' "${DATA}" --include='*.md' | grep -v "/knowledgebases/handbook/sources/" | grep -q .; then fail "an upload to an unknown KB was stored somewhere"; fi
# A sources folder that is a link.
upload 422 "upload through a linked sources folder" linked '"through.md"' "${TEMP_RUNTIME}/small.txt"
expect 422 "list a linked sources folder" GET "${KB}/linked/sources"
expect 422 "remove through a linked sources folder" DELETE "${KB}/linked/sources/${MD_ID}"
[[ -z "$(ls -A "${DATA}/outside-sources")" ]] || fail "a document was written through a link: $(ls "${DATA}/outside-sources")"
# A full KB, by count and by size.
upload 409 "upload to a KB with 200 documents" full '"one-more.md"' "${TEMP_RUNTIME}/small.txt" too_many_documents
[[ "$(ls "${DATA}/personas/keeper/knowledgebases/full/sources" | wc -l | tr -d ' ')" == 200 ]] || fail "a refused upload was stored in the full KB"
upload 409 "upload to a KB with 20 MB of documents, past the 5 MiB a KB holds" heavy '"one-more.md"' "${TEMP_RUNTIME}/small.txt" knowledgebase_full

# Size. A document over 5 MiB in a request under the request limit is refused by its own size.
node -e 'require("fs").writeFileSync(process.argv[1], "a".repeat(5 * 1024 * 1024))' "${TEMP_RUNTIME}/exact.txt"
node -e 'require("fs").writeFileSync(process.argv[1], "a".repeat(5 * 1024 * 1024 + 1))' "${TEMP_RUNTIME}/over.txt"
upload 413 "a document one byte over the limit" handbook '"over.txt"' "${TEMP_RUNTIME}/over.txt" '"code": "too_large"'
grep -qF '5 MB' "${BODY}" || fail "the size refusal does not state the limit: $(cat "${BODY}")"
printf '%s' '{"id":"sizes"}' > "${REQ}"
expect 201 "create a KB for sizes" POST "${KB}" "${REQ}"
upload 201 "a document exactly at the limit" sizes '"exact.txt"' "${TEMP_RUNTIME}/exact.txt"
body_check "its size" 'b.document.size === 5 * 1024 * 1024'
# A document of the largest size is split and indexed while /health is asked: the gateway keeps answering.
slowest=0
state=indexing
index_started="$(date +%s)"
for _ in $(seq 1 900); do
  took="$(curl -s -o /dev/null -w '%{time_total}' "${BASE}/health")"
  slowest="$(node -e 'console.log(Math.max(Number(process.argv[1]), Number(process.argv[2])))' "${slowest}" "${took}")"
  [[ "$(call GET "${KB}/sizes/sources")" == 200 ]] || fail "list sizes: $(cat "${BODY}")"
  state="$(field 'b.index.state')"
  [[ "${state}" == indexing ]] || break
  sleep 0.05
done
[[ "${state}" == ready ]] || fail "a document of the largest size: expected the state ready, got ${state}: $(cat "${BODY}")"
body_check "a document of the largest size is indexed whole" 'b.index.entryCount === 3496 && b.documents[0].parts === 3496 && !("partial" in b.index)'
node -e 'process.exit(Number(process.argv[1]) < 0.5 ? 0 : 1)' "${slowest}" || fail "/health took ${slowest}s while a document of the largest size was indexed"
echo "a 5 MiB document: 3496 parts indexed and embedded (stub) in about $(( $(date +%s) - index_started )) s, slowest /health ${slowest} s"
# A request over the request limit is refused before it is read (a declared length), or while it is read (none declared).
node -e 'const fs=require("fs"); fs.writeFileSync(process.argv[1], JSON.stringify({ kind: "document", title: "huge.txt", content: "a".repeat(13 * 1024 * 1024) })); fs.writeFileSync(process.argv[2], JSON.stringify({ kind: "document", title: "huge2.txt", content: "a".repeat(64 * 1024 * 1024) }))' "${TEMP_RUNTIME}/huge.json" "${TEMP_RUNTIME}/huge2.json"
expect 413 "a request over the limit, length declared" POST "${KB}/handbook/sources" "${TEMP_RUNTIME}/huge.json" request_too_large
grep -qF '5 MB' "${BODY}" || fail "the request refusal does not state the limit: $(cat "${BODY}")"
# With no declared length (chunked), while /health is asked at the same time.
( curl -s -o "${TEMP_RUNTIME}/chunked.json" -w '%{http_code}' -X POST "${ADMIN[@]}" -H 'Transfer-Encoding: chunked' -H 'Expect:' --limit-rate 40M -T "${TEMP_RUNTIME}/huge2.json" "${BASE}${KB}/handbook/sources" > "${TEMP_RUNTIME}/chunked.code" 2>/dev/null || true ) &
chunked_pid=$!
slowest=0
for _ in $(seq 1 12); do
  took="$(curl -s -o /dev/null -w '%{time_total}' "${BASE}/health")"
  slowest="$(node -e 'console.log(Math.max(Number(process.argv[1]), Number(process.argv[2])))' "${slowest}" "${took}")"
  sleep 0.05
done
wait "${chunked_pid}" || true
[[ "$(cat "${TEMP_RUNTIME}/chunked.code")" == 413 ]] || fail "a chunked request over the limit: expected 413, got $(cat "${TEMP_RUNTIME}/chunked.code"): $(head -c 300 "${TEMP_RUNTIME}/chunked.json")"
grep -qF request_too_large "${TEMP_RUNTIME}/chunked.json" || fail "a chunked request over the limit was refused another way: $(head -c 300 "${TEMP_RUNTIME}/chunked.json")"
node -e 'process.exit(Number(process.argv[1]) < 0.5 ? 0 : 1)' "${slowest}" || fail "/health took ${slowest}s while a large upload was refused"
# The old kinds keep the admin API's 256 KB.
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ kind: "text", name: "big-paste", text: "a".repeat(300 * 1024) }))' "${REQ}"
expect 400 "pasted text over 256 KB" POST "${KB}/handbook/sources" "${REQ}" "request body too large"
expect 200 "nothing oversized was stored" GET "${KB}/handbook/sources"
body_check "nothing oversized was stored" 'b.documents.length === 7 && !b.documents.some((d) => /huge|over|big-paste|stray|one-more|through/.test(d.title))'

# Callers who are not admins: the user role, the service token alone, no user id.
doc '"sneak.md"' "${TEMP_RUNTIME}/small.txt"
expect 200 "a document to try to remove" GET "${KB}/handbook/sources"
KEEP_ID="$(field 'b.documents.find((d) => d.uploaded).id')"
for method in POST GET DELETE; do
  path="${KB}/handbook/sources"; [[ "${method}" == DELETE ]] && path="${path}/${KEEP_ID}"
  gate 403 "${method} as a regular user" "${method}" "${path}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user'
  gate 401 "${method} with the service token only" "${method}" "${path}" "${SERVICE[@]}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-user'
  gate 401 "${method} with no credentials" "${method}" "${path}"
done
gate 400 "an upload with no user id" POST "${KB}/handbook/sources" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin'
gate 400 "a removal with no user id" DELETE "${KB}/handbook/sources/${KEEP_ID}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin'
expect 200 "after the refused callers" GET "${KB}/handbook/sources"
KEEP_ID="${KEEP_ID}" body_check "a non-admin changed nothing" 'b.documents.length === 7 && b.documents.some((d) => d.id === process.env.KEEP_ID) && !b.documents.some((d) => d.title === "sneak.md")'
echo "refusals ok"

# --- 5. Ten uploads, at most two index runs; an embedder that fails; none.
printf '%s' '{"id":"batch"}' > "${REQ}"
expect 201 "create a KB for a batch" POST "${KB}" "${REQ}"
for n in $(seq 1 10); do
  printf 'Batch file %s.\n' "${n}" > "${TEMP_RUNTIME}/batch.txt"
  upload 201 "batch upload ${n}" batch "\"batch-${n}.txt\"" "${TEMP_RUNTIME}/batch.txt"
done
wait_state batch ready
body_check "a batch is indexed whole" 'b.documents.length === 10 && b.index.entryCount === 10'
[[ "$(runs batch)" -ge 1 && "$(runs batch)" -le 2 ]] || fail "ten uploads in a row caused $(runs batch) index runs"
# The same while a run is going: the nine that come meanwhile share one more run.
printf '%s' '{"id":"slowbatch"}' > "${REQ}"
expect 201 "create a KB for a slow batch" POST "${KB}" "${REQ}"
stub_mode slow
printf 'Slow batch file 1.\n' > "${TEMP_RUNTIME}/batch.txt"
upload 201 "slow batch upload 1" slowbatch '"slow-1.txt"' "${TEMP_RUNTIME}/batch.txt"
for _ in $(seq 1 60); do [[ "$(stub_requests)" -gt 0 ]] && break; sleep 0.1; done
[[ "$(stub_requests)" -gt 0 ]] || fail "the first run never reached the embedder"
for n in $(seq 2 10); do
  printf 'Slow batch file %s.\n' "${n}" > "${TEMP_RUNTIME}/batch.txt"
  upload 201 "slow batch upload ${n}" slowbatch "\"slow-${n}.txt\"" "${TEMP_RUNTIME}/batch.txt"
done
expect 200 "list while a run is going" GET "${KB}/slowbatch/sources"
body_check "indexing while a run is going" 'b.index.state === "indexing" && b.documents.length === 10'
wait_state slowbatch ready 60
body_check "a slow batch is indexed whole" 'b.index.entryCount === 10'
[[ "$(runs slowbatch)" == 2 ]] || fail "ten uploads around a running index caused $(runs slowbatch) runs, expected 2"
stub_mode ok

printf '%s' '{"id":"down"}' > "${REQ}"
expect 201 "create a KB for a failing embedder" POST "${KB}" "${REQ}"
stub_mode fail
upload 201 "upload while the embedder is down" down '"kept.txt"' "${TEMP_RUNTIME}/small.txt"
wait_state down ready
body_check "embedder down" 'b.index.state === "ready" && b.documents.length === 1 && b.documents[0].title === "kept.txt" && b.index.entryCount === 1 && /matching words/.test(b.index.message) && /embedder failed/.test(b.index.message)'
grep -q 'stub embedder is down' "${BODY}" && fail "the state repeats the embedder's own error: $(cat "${BODY}")"
stub_mode ok
set_config 'del c["memory"]["embeddingProvider"]'
printf 'Second file.\n' > "${TEMP_RUNTIME}/second.txt"
upload 201 "upload with no embedder set up" down '"second.txt"' "${TEMP_RUNTIME}/second.txt"
wait_state down ready
body_check "no embedder" 'b.index.state === "ready" && b.documents.length === 2 && b.index.entryCount === 2 && /no embedding provider is set up/.test(b.index.message)'
set_config 'c["memory"]["embeddingProvider"] = "ollama:kbupload-stub"'
printf 'Third file.\n' > "${TEMP_RUNTIME}/third.txt"
upload 201 "upload once the embedder is back" down '"third.txt"' "${TEMP_RUNTIME}/third.txt"
wait_state down ready
# A run that fails for a reason the state does not show (here the audit file cannot be written once the
# index is made): the message names the ingest route, and an ingest clears it.
printf 'Fourth file.\n' > "${TEMP_RUNTIME}/fourth.txt"
upload 201 "upload before a run that fails" down '"fourth.txt"' "${TEMP_RUNTIME}/fourth.txt"
mv "${DATA}/admin/audit.jsonl" "${DATA}/admin/audit.kept" && mkdir "${DATA}/admin/audit.jsonl"
wait_state down error
rmdir "${DATA}/admin/audit.jsonl" && mv "${DATA}/admin/audit.kept" "${DATA}/admin/audit.jsonl"
body_check "a failed run on a private knowledge base says how to try again" 'b.index.message === "Indexing failed. Ingest again; if it keeps failing, the gateway log has the reason."'
grep -q 'indexing knowledge base .* after an upload failed' "${TEMP_RUNTIME}/gateway.log" || fail "the gateway log does not have the reason for the failed run"
printf '{}' > "${REQ}"
expect 200 "ingest after a failed run" POST "${KB}/down/ingest" "${REQ}"
expect 200 "list after the ingest that follows a failed run" GET "${KB}/down/sources"
body_check "the ingest cleared the failed run" 'b.index.state === "ready" && b.documents.length === 4 && b.index.entryCount === 4'
echo "index runs and embedder failures ok"

# --- 6. Audit: ids and sizes; never the text, a title or a host path. No answer names a host path.
AUDIT="${DATA}/admin/audit.jsonl"
node -e '
  const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => JSON.parse(line));
  const fail = (message) => { console.error(message); process.exit(1); };
  const added = lines.find((l) => l.action === "persona_kb_document_added" && l.document === process.env.MD_ID);
  if (!added || added.userId !== "smoke-admin" || added.persona !== "keeper" || added.knowledgebase !== "handbook" || added.bytes !== Number(process.env.EXPECT_MD) || added.titleLength !== "Site Handbook.md".length) fail("the upload audit line is wrong: " + JSON.stringify(added));
  const removed = lines.find((l) => l.action === "persona_kb_document_removed" && l.document === process.env.TXT_ID);
  if (!removed || removed.userId !== "smoke-admin" || removed.knowledgebase !== "handbook" || !(removed.bytes > 0)) fail("the removal audit line is wrong: " + JSON.stringify(removed));
  if (!lines.some((l) => l.action === "persona_kb_reindexed" && l.userId === "gateway" && l.knowledgebase === "handbook" && l.entries === 3 && l.vectors === "ready")) fail("no audit line for the background index");
  if (!lines.some((l) => l.action === "persona_kb_reindexed" && l.knowledgebase === "down" && l.vectors === "missing")) fail("no audit line for an index without vectors");
  for (const reason of ["unsupported_type", "not_text", "too_large", "document_exists", "too_many_documents", "knowledgebase_full", "not_uploaded", "not_found", "invalid_knowledgebase"]) {
    if (!lines.some((l) => l.action === "refused" && l.reason === reason)) fail("no audit line for a refusal: " + reason);
  }
  if (lines.filter((l) => l.action === "refused" && l.status === 403 && /\/sources/.test(l.path ?? "")).length < 3) fail("the regular user was not audited");
' "${AUDIT}"
for text in "${MD_FACT}" "${TXT_FACT}" "Site Handbook" "dock-notes" "passwd" "Injected" "Broke out" "Plain text" "Batch file" "${RUNTIME_NAME}"; do
  grep -qF -- "${text}" "${AUDIT}" && fail "the audit log holds '${text}': $(grep -F -- "${text}" "${AUDIT}" | head -3)"
done
# The check above can fail: the ids it does hold are there.
grep -qF "${MD_ID}" "${AUDIT}" || fail "the audit log lacks a document id, so the check above proved nothing"
grep -qF -- "${RUNTIME_NAME}" "${SEEN}" && fail "an answer names a host path: $(grep -F -- "${RUNTIME_NAME}" "${SEEN}" | head -3)"
grep -qF -- "/knowledgebases/handbook/sources/" "${SEEN}" && fail "an answer names a path under the knowledge base"
grep -qF '"index"' "${SEEN}" || fail "no answers were recorded, so the check above proved nothing"
echo "audit ok"
fi

# --- 7. The agent's own documents: the shared knowledge base "documents".
# A fresh runtime with no personas and its own gateway. Recall is left at its
# defaults: no knowledgebases section in the config, and memory.autoRecall unset.
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/fresh"
export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent"
export CAPTURE="${MINDSTONE_AGENT_RUNTIME_DIR}/capture.jsonl"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init-fresh.log"
# The built-in personas count as seeded (persona/defaults.ts), so this fresh runtime starts with none.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
DATA="${MINDSTONE_AGENT_RUNTIME_DIR}/mindstone"
AUDIT="${DATA}/admin/audit.jsonl"
KBS="${DATA}/knowledgebases"
DOCS="/admin/knowledgebases/documents/sources"
: > "${SEEN}"
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "KBU_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "KBU_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "kbupload", "captureFile": os.environ["CAPTURE"]}}
c["memory"] = {"embeddingProvider": "ollama:kbupload-stub"}
assert "knowledgebases" not in c and "personas" not in c, "the fresh config already sets knowledge bases or personas"
p.write_text(json.dumps(c, indent=2) + "\n")
PY
[[ -z "$(find "${DATA}/personas" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" && ! -e "${KBS}" ]] || fail "the fresh runtime already holds personas or knowledge bases: $(ls -A "${DATA}")"
stub_mode ok
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway-fresh.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || fail "the gateway did not start on the fresh runtime: $(cat "${TEMP_RUNTIME}/gateway-fresh.log")"
CONFIG_SUM="$(cksum < "${DATA}/config.json")"
# No restart and no config change from here to the end of this section.
same_gateway() { kill -0 "${gateway_pid}" 2>/dev/null && [[ "$(cksum < "${DATA}/config.json")" == "${CONFIG_SUM}" ]] || fail "$1: the gateway was restarted or its config changed"; }
kb_tree() { { find "${KBS}" 2>/dev/null || true; } | sort; if [[ -e "${KBS}" ]]; then echo "the folder is there"; else echo "no folder"; fi; }
prompt_from_capture() { node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean); process.stdout.write(JSON.parse(l.pop()).messages.map((m)=>m.text??"").join("\n"))' "${CAPTURE}" > "${TEMP_RUNTIME}/prompt.txt"; }
ask_user() { # ask_user <conversation> <question>: a regular Console user's turn
  : > "${CAPTURE}"
  local code
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'content-type: application/json' -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' -H "x-mindstone-conversation-id: $1" -d "{\"model\":\"mindstone/default\",\"messages\":[{\"role\":\"user\",\"content\":\"$2\"}]}" "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || fail "the regular user's chat failed (${code}): $(cat "${BODY}")"
  prompt_from_capture
}
run_agent() { # run_agent <JSON body>: an App Engine run of the default agent
  : > "${CAPTURE}"
  local code
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'content-type: application/json' -d "$1" "${BASE}/agents/default/runs")"
  [[ "${code}" == 200 ]] || fail "the run failed (${code}): $(cat "${BODY}")"
  prompt_from_capture
}
wait_docs() { # wait_docs <state> [seconds]
  local want="$1" tries="$(( ${2:-40} * 4 ))" state=""
  for _ in $(seq 1 "${tries}"); do
    [[ "$(call GET "${DOCS}")" == 200 ]] || fail "list the documents: $(cat "${BODY}")"
    state="$(field 'b.index.state')"
    [[ "${state}" == "${want}" ]] && return 0
    [[ "${state}" == "indexing" ]] || break
    sleep 0.25
  done
  fail "the documents knowledge base: expected the state ${want}, got ${state}: $(cat "${BODY}")"
}
shared_runs() { grep -c '"action":"kb_reindexed","knowledgebase":"documents"' "${AUDIT}" || true; }
show() { echo "    $1: $(cat "${BODY}")"; }
node -e '
  const fs = require("fs");
  const dir = process.argv[1];
  const filler = (n, sentences) => Array.from({ length: sentences }, (_, s) => `Entry ${n}.${s} notes that the stock ledger row ${n * 37 + s} was checked against the pallet count and the totals agreed.`).join(" ");
  const paragraphs = Array.from({ length: 40 }, (_, n) => (n === 39 ? `${filler(n, 12)} The cold store override phrase is TOPAZ-7742-WREN, kept by the yard manager.` : filler(n, 13)));
  fs.writeFileSync(`${dir}/operations.txt`, `${paragraphs.join("\n\n")}\n`);
  fs.writeFileSync(`${dir}/many-sections.md`, Array.from({ length: 7500 }, (_, n) => `## Section ${n + 1}\n\nItem ${n + 1} is on shelf ${n + 1}.`).join("\n\n"));
  fs.writeFileSync(`${dir}/too-large.txt`, "a".repeat(5 * 1024 * 1024 + 1));
' "${TEMP_RUNTIME}"
printf 'Plain text.\n' > "${TEMP_RUNTIME}/small.txt"
printf ' \n' > "${TEMP_RUNTIME}/blank.txt"
[[ "$(wc -c < "${TEMP_RUNTIME}/operations.txt" | tr -d ' ')" -gt 55000 ]] || fail "the long document is not long"
SHARED_FACT="TOPAZ-7742-WREN"
SHARED_QUESTION="What is the cold store override phrase?"

# Before the first upload: an empty list, and nothing is created by asking.
before="$(kb_tree)"
everything="$(find "${DATA}" | sort)"
expect 200 "list before the first upload" GET "${DOCS}"
[[ "$(find "${DATA}" | sort)" == "${everything}" ]] || fail "listing the documents changed the data folder: $(find "${DATA}" | sort)"
show "GET before the first upload"
body_check "before the first upload" 'b.ok === true && b.exists === false && Array.isArray(b.documents) && b.documents.length === 0 && JSON.stringify(b.index) === JSON.stringify({ state: "ready", entryCount: 0 }) && JSON.stringify(b.sources) === JSON.stringify({ text: [], urls: [] }) && b.limits.maxDocumentBytes === 5 * 1024 * 1024 && b.limits.maxDocuments === 200 && b.limits.maxTotalBytes === 5 * 1024 * 1024 && b.limits.maxParts === 7000 && Object.keys(b.limits).length === 8'
expect 404 "remove before there is a knowledge base" DELETE "${DOCS}/doc-000000000-000000000000" "" not_found
[[ "$(kb_tree)" == "${before}" && ! -e "${KBS}" ]] || fail "asking for the documents created something: $(kb_tree)"
expect 200 "the knowledge base list before the first upload" GET "/admin/knowledgebases"
body_check "no knowledge bases yet" 'Array.isArray(b.knowledgebases) && b.knowledgebases.length === 0'
ask conv-shared-none "${SHARED_QUESTION}"
in_prompt "${SHARED_FACT}" && fail "the fact is in the prompt before any upload: the checks below would prove nothing"

# A refused first upload leaves no knowledge base behind, with or without the knowledge bases folder there.
refused_first() { # refused_first <status> <what> <body part>: ${REQ} holds the request
  expect "$1" "$2" POST "${DOCS}" "${REQ}" "$3"
  [[ "$(kb_tree)" == "${before}" ]] || fail "$2: a refused first upload left something behind: $(kb_tree)"
}
doc '"report.pdf"' "${TEMP_RUNTIME}/small.txt"; refused_first 415 "a first upload of another type" unsupported_type
doc '"too-large.txt"' "${TEMP_RUNTIME}/too-large.txt"; refused_first 413 "a first upload that is too large" '"code": "too_large"'
doc '"blank.txt"' "${TEMP_RUNTIME}/blank.txt"; refused_first 400 "a blank first upload" empty_document
printf '%s' '{"kind":"document","title":"nul.md","content":"a\u0000b"}' > "${REQ}"; refused_first 400 "a first upload with a NUL" not_text
printf '%s' '{"kind":"document","title":"a.md","content":"x","name":"mine"}' > "${REQ}"; refused_first 400 "a first upload with an unknown field" invalid_document
# Other kinds are not taken here.
printf '%s' '{"kind":"text","name":"pasted","text":"# Pasted\n\nPasted text.\n"}' > "${REQ}"; refused_first 400 "pasted text on the shared base" unsupported_kind
printf '%s' '{"kind":"url","url":"https://example.com/page"}' > "${REQ}"; refused_first 400 "a URL source on the shared base" unsupported_kind
printf '%s' '{"title":"a.md","content":"x"}' > "${REQ}"; refused_first 400 "no kind on the shared base" unsupported_kind
mkdir "${KBS}"
with_folder="$(kb_tree)"
doc '"report.pdf"' "${TEMP_RUNTIME}/small.txt"
expect 415 "a refused first upload with the folder there" POST "${DOCS}" "${REQ}" unsupported_type
[[ "$(kb_tree)" == "${with_folder}" && -z "$(ls -A "${KBS}")" ]] || fail "a refused first upload left something in the knowledge bases folder: $(ls -A "${KBS}")"
rmdir "${KBS}"
# Only the id "documents" is served.
doc '"stray.md"' "${TEMP_RUNTIME}/small.txt"
for other in other Documents documents2 ..%2Fdocuments; do
  expect 404 "list ${other} on the shared base" GET "/admin/knowledgebases/${other}/sources"
  expect 404 "upload to ${other} on the shared base" POST "/admin/knowledgebases/${other}/sources" "${REQ}"
  expect 404 "remove from ${other} on the shared base" DELETE "/admin/knowledgebases/${other}/sources/doc-000000000-000000000000"
done
expect 404 "a path under a document id" DELETE "${DOCS}/doc-000000000-000000000000/more"
[[ "$(kb_tree)" == "${before}" ]] || fail "a request for another id created something: $(kb_tree)"
# Callers who are not admins, as on the private base.
doc '"sneak.md"' "${TEMP_RUNTIME}/small.txt"
for method in POST GET DELETE; do
  path="${DOCS}"; [[ "${method}" == DELETE ]] && path="${path}/doc-000000000-000000000000"
  gate 403 "shared: ${method} as a regular user" "${method}" "${path}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user'
  gate 401 "shared: ${method} with the service token only" "${method}" "${path}" "${SERVICE[@]}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-user'
  gate 401 "shared: ${method} with no credentials" "${method}" "${path}"
done
gate 400 "shared: an upload with no user id" POST "${DOCS}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin'
gate 400 "shared: a removal with no user id" DELETE "${DOCS}/doc-000000000-000000000000" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${KBU_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin'
[[ "$(kb_tree)" == "${before}" ]] || fail "a caller who is not an admin created something: $(kb_tree)"
echo "shared: before the first upload ok"

# The first upload makes the knowledge base; the document's one fact is in its last paragraph.
doc '"Operations Manual.txt"' "${TEMP_RUNTIME}/operations.txt"
expect 201 "the first upload" POST "${DOCS}" "${REQ}"
echo "    first POST: $(cat "${BODY}")"
export EXPECT_OPS="$(wc -c < "${TEMP_RUNTIME}/operations.txt" | tr -d ' ')"
body_check "the first upload's answer" 'b.ok === true && /^doc-[0-9a-z]{9}-[0-9a-f]{12}$/.test(b.document.id) && b.document.title === "Operations Manual.txt" && b.document.size === Number(process.env.EXPECT_OPS) && Date.now() - Date.parse(b.document.addedAt) < 60000 && b.document.uploaded === true && JSON.stringify(Object.keys(b.document).sort()) === JSON.stringify(["addedAt", "id", "size", "title", "uploaded"]) && JSON.stringify(b.index) === JSON.stringify({ state: "indexing" }) && JSON.stringify(Object.keys(b).sort()) === JSON.stringify(["document", "index", "ok"])'
OPS_ID="$(field 'b.document.id')"
export OPS_ID
node -e '
  const fs = require("fs");
  const dir = process.argv[1];
  const fail = (message) => { console.error(message); process.exit(1); };
  if (fs.lstatSync(dir).isSymbolicLink() || !fs.lstatSync(dir).isDirectory()) fail("documents is not a real folder");
  if ((fs.statSync(dir).mode & 0o777) !== 0o700) fail("documents was not made for the gateway user only: mode " + (fs.statSync(dir).mode & 0o777).toString(8));
  const catalog = JSON.parse(fs.readFileSync(`${dir}/kb.json`, "utf8"));
  if (catalog.id !== "documents" || catalog.name !== "Documents" || typeof catalog.version !== "string") fail("kb.json is not the documents knowledge base: " + JSON.stringify(catalog));
  if (JSON.stringify(fs.readdirSync(`${dir}/sources`)) !== JSON.stringify([`${process.env.OPS_ID}.md`])) fail("sources/ holds something other than the one generated name: " + fs.readdirSync(`${dir}/sources`));
  const left = fs.readdirSync(`${dir}/..`).filter((name) => name !== "documents");
  if (left.length) fail("the knowledge bases folder holds more than documents: " + left);
' "${KBS}/documents"
expect 200 "list right after the first upload" GET "${DOCS}"
body_check "right after the first upload" 'b.exists === true && b.index.state === "indexing" && b.documents.length === 1 && b.documents[0].id === process.env.OPS_ID && b.documents[0].uploaded === true'
wait_docs ready 60
show "GET after the first upload"
body_check "the first document is indexed whole" 'b.exists === true && b.documents.length === 1 && b.documents[0].title === "Operations Manual.txt" && b.documents[0].parts === 40 && b.index.entryCount === 40 && !Number.isNaN(Date.parse(b.index.indexedAt)) && !("message" in b.index) && !("partial" in b.index) && Array.isArray(b.sources.urls) && Object.keys(b.limits).length === 8'
[[ -f "${KBS}/documents/index.json" && -f "${KBS}/documents/vectors.json" ]] || fail "the background index wrote no index or vectors"
# (a) An owner's chat with no persona, on the next turn: no restart, no config change.
same_gateway "before the owner's turn"
ask conv-shared-owner "${SHARED_QUESTION}"
for text in "${SHARED_FACT}" 'Knowledgebase "Documents" (documents)' "source: Operations Manual.txt" "- Operations Manual.txt (part 40 of 40): "; do in_prompt "${text}" || fail "(a) the owner's chat: '${text}' is missing from the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"; done
in_prompt "source: doc-" && fail "the recall text names a generated file name"
[[ -z "$(find "${DATA}/personas" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" ]] || fail "a persona appeared in the fresh runtime"
# (b) A regular Console user's chat is not given it.
ask_user conv-shared-user "${SHARED_QUESTION}"
in_prompt "${SHARED_QUESTION}" || fail "(b) control: the regular user's prompt was not captured"
in_prompt "${SHARED_FACT}" && fail "(b) a regular user's chat was given the owner's document: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "Operations Manual" && fail "(b) a regular user's chat names the owner's document"
# (c) App Engine runs, as the code behaves today: a shared knowledge base carries no scope, so a run
# with any scope is given it (the default memoryScope, and each named one); memoryScope "none" is not.
for scope in '"tenantId":"t1","userId":"u1"' '"appId":"shop"' '"userId":"u9"' '"appId":"shop","tenantId":"acme","userId":"cust7","memoryScope":"user"' '"tenantId":"t1","memoryScope":"tenant"' '"appId":"shop","memoryScope":"app"'; do
  run_agent "{\"input\":\"${SHARED_QUESTION}\",${scope}}"
  in_prompt "${SHARED_FACT}" || fail "(c) a run with the scope {${scope}} was not given the shared document: this pins what the code does today"
  in_prompt "source: Operations Manual.txt" || fail "(c) a run with the scope {${scope}} does not cite the document"
done
run_agent "{\"input\":\"${SHARED_QUESTION}\",\"tenantId\":\"t1\",\"userId\":\"u1\",\"memoryScope\":\"none\"}"
in_prompt "${SHARED_QUESTION}" || fail "(c) control: the run's prompt was not captured"
in_prompt "${SHARED_FACT}" && fail "(c) a run with memoryScope none was given the shared document"
run_agent "{\"input\":\"${SHARED_QUESTION}\"}"
in_prompt "${SHARED_FACT}" || fail "(c) an owner's run with no scope was not given the shared document"
same_gateway "after the turns"
echo "shared: first upload, index and who recalls it (a, b, c) ok"

# The other routes on /admin/knowledgebases still behave, with the new knowledge base there.
expect 200 "the knowledge base list" GET "/admin/knowledgebases"
body_check "documents is in the list" 'b.knowledgebases.length === 1 && b.knowledgebases[0].id === "documents" && b.knowledgebases[0].name === "Documents" && b.knowledgebases[0].indexed === true && b.knowledgebases[0].entryCount === 40 && b.knowledgebases[0].sourceCount === 1 && !("error" in b.knowledgebases[0])'
printf '{}' > "${REQ}"
expect 200 "reembed reset on documents" POST "/admin/knowledgebases/documents/reembed" "${REQ}"
expect 404 "reembed reset on an unknown knowledge base" POST "/admin/knowledgebases/ghost/reembed" "${REQ}" not_found
# The CLI, against the same knowledge base.
./scripts/mindstone kb list > "${TEMP_RUNTIME}/cli.txt" 2>&1 || fail "mindstone kb list failed: $(cat "${TEMP_RUNTIME}/cli.txt")"
grep -q 'documents' "${TEMP_RUNTIME}/cli.txt" && grep -q 'sources=1 entries=40 indexed' "${TEMP_RUNTIME}/cli.txt" || fail "mindstone kb list does not show documents: $(cat "${TEMP_RUNTIME}/cli.txt")"
./scripts/mindstone kb status documents --json > "${TEMP_RUNTIME}/cli.json" 2>"${TEMP_RUNTIME}/cli.err" || fail "mindstone kb status failed: $(cat "${TEMP_RUNTIME}/cli.err")"
node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const k=s.status ?? s; if (!(k.indexed === true && k.entryCount === 40 && k.staleCount === 0)) { console.error("kb status: " + JSON.stringify(s).slice(0, 800)); process.exit(1); }' "${TEMP_RUNTIME}/cli.json"
./scripts/mindstone kb search documents "cold store override phrase" > "${TEMP_RUNTIME}/cli.txt" 2>&1 || fail "mindstone kb search failed: $(cat "${TEMP_RUNTIME}/cli.txt")"
grep -qF 'Operations Manual.txt (part 40 of 40)' "${TEMP_RUNTIME}/cli.txt" || fail "mindstone kb search does not find the part: $(head -c 1500 "${TEMP_RUNTIME}/cli.txt")"
echo "    mindstone kb search prints, for a part: $(grep -A1 -F 'Operations Manual.txt (part 40 of 40)' "${TEMP_RUNTIME}/cli.txt" | head -c 300 | tr '\n' ' ')"
# The plain output shows the start of the part (its summary); --json holds the part's whole text.
./scripts/mindstone kb search documents "cold store override phrase" --json > "${TEMP_RUNTIME}/cli.json" 2>"${TEMP_RUNTIME}/cli.err" || fail "mindstone kb search --json failed: $(cat "${TEMP_RUNTIME}/cli.err")"
grep -qF "${SHARED_FACT}" "${TEMP_RUNTIME}/cli.json" || fail "mindstone kb search --json does not hold the fact"
./scripts/mindstone kb ingest documents --json > "${TEMP_RUNTIME}/cli.json" 2>"${TEMP_RUNTIME}/cli.err" || fail "mindstone kb ingest failed: $(cat "${TEMP_RUNTIME}/cli.err")"
node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (!(r.ok === true && r.entryCount === 40 && r.vectors.state === "ready")) { console.error("kb ingest: " + JSON.stringify(r).slice(0, 800)); process.exit(1); }' "${TEMP_RUNTIME}/cli.json"
expect 200 "list after a CLI ingest" GET "${DOCS}"
body_check "ready after a CLI ingest" 'b.index.state === "ready" && b.index.entryCount === 40 && b.documents[0].parts === 40'
ask conv-shared-after-cli "${SHARED_QUESTION}"
in_prompt "${SHARED_FACT}" || fail "the document is not recalled after a CLI ingest"
echo "shared: other routes and the CLI ok"

# (d) Personas, chosen for one run each (no config change). One that lists knowledge bases is
# given only those; one that lists none is given every shared one. A second shared knowledge
# base, made on the host, keeps working beside documents.
python3 - <<'PY'
import json, os, pathlib
data = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone"
def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text(text)
write(data / "knowledgebases" / "handmade" / "kb.json", json.dumps({"name": "Handmade", "version": "0.1.0"}))
write(data / "knowledgebases" / "handmade" / "sources" / "notes.md", "# Notes\n\nThe cold store spare key is GARNET-1180-ELM.\n")
for pid, kbs in [("narrow", ["handmade"]), ("lists-documents", ["documents"]), ("wide", None)]:
    write(data / "personas" / pid / "PERSONA.md", f"# {pid}\n\nPersona sentinel {pid.upper()}.\n")
    if kbs is not None: write(data / "personas" / pid / "knowledgebases.json", json.dumps(kbs))
PY
./scripts/mindstone kb ingest handmade --json > "${TEMP_RUNTIME}/cli.json" 2>"${TEMP_RUNTIME}/cli.err" || fail "mindstone kb ingest handmade failed: $(cat "${TEMP_RUNTIME}/cli.err")"
HOST_KB_FACT="GARNET-1180-ELM"
PERSONA_QUESTION="What is the cold store override phrase, and the cold store spare key?"
persona_run() { # persona_run <persona id>
  run_agent "{\"input\":\"${PERSONA_QUESTION}\",\"personaId\":\"$1\"}"
  in_prompt "Persona sentinel $(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" || fail "(d) control: the run did not answer as the persona $1: $(head -c 1500 "${TEMP_RUNTIME}/prompt.txt")"
}
ask conv-shared-two-kbs "${PERSONA_QUESTION}"
in_prompt "${SHARED_FACT}" && in_prompt "${HOST_KB_FACT}" || fail "with no persona, both shared knowledge bases are recalled: one is missing"
persona_run narrow
in_prompt "${HOST_KB_FACT}" || fail "(d) control: a persona that lists handmade was not given it"
in_prompt "${SHARED_FACT}" && fail "(d) a persona that lists other knowledge bases was given documents"
in_prompt "Operations Manual" && fail "(d) a persona that lists other knowledge bases cites documents"
persona_run lists-documents
in_prompt "${SHARED_FACT}" || fail "(d) a persona that lists documents was not given it"
in_prompt "${HOST_KB_FACT}" && fail "(d) control: a persona that lists only documents was given handmade"
persona_run wide
in_prompt "${SHARED_FACT}" && in_prompt "${HOST_KB_FACT}" || fail "(d) a persona that lists no knowledge bases was not given every shared one"
same_gateway "after the persona runs"
expect 200 "the knowledge base list with two" GET "/admin/knowledgebases"
body_check "both are listed" 'b.knowledgebases.map((k) => k.id).join() === "documents,handmade"'
HANDMADE_SUM="$(cd "${KBS}/handmade" && find . -type f | sort | xargs cksum)"
echo "shared: personas (d) ok"

# Indexing after uploads is gathered: five in a row cause at most two runs.
runs_before="$(shared_runs)"
for n in 1 2 3 4 5; do
  printf 'Shared batch file %s.\n' "${n}" > "${TEMP_RUNTIME}/batch.txt"
  doc "\"shared-batch-${n}.txt\"" "${TEMP_RUNTIME}/batch.txt"
  expect 201 "shared batch upload ${n}" POST "${DOCS}" "${REQ}"
done
doc '"SHARED-BATCH-1.txt"' "${TEMP_RUNTIME}/batch.txt"
expect 409 "the same name again on the shared base" POST "${DOCS}" "${REQ}" document_exists
wait_docs ready 60
body_check "a shared batch is indexed whole" 'b.documents.length === 6 && b.index.entryCount === 45'
runs_after="$(shared_runs)"
[[ "$(( runs_after - runs_before ))" -ge 1 && "$(( runs_after - runs_before ))" -le 2 ]] || fail "five uploads in a row caused $(( runs_after - runs_before )) index runs on the shared base"
# Past the limit of parts: indexed up to the limit, and the state says what is not indexed whole.
doc '"Many Sections.md"' "${TEMP_RUNTIME}/many-sections.md"
expect 201 "upload a .md of 7,500 short sections to the shared base" POST "${DOCS}" "${REQ}"
SECTIONS_ID="$(field 'b.document.id')"
export SECTIONS_ID
wait_docs error 180
body_check "the shared index holds the limit of parts" 'b.index.entryCount === 7000 && b.index.partial.maxParts === 7000 && b.index.partial.documents.length === 1 && b.index.partial.documents[0].id === process.env.SECTIONS_ID && b.index.partial.documents[0].indexedParts === 7000 - 45 && /at most 7,000 parts/.test(b.index.message) && /Remove a document, or merge its short sections so it makes fewer parts\./.test(b.index.message) && !/another knowledge base/.test(b.index.message)'
expect 200 "remove the large document from the shared base" DELETE "${DOCS}/${SECTIONS_ID}"
wait_docs ready 60
body_check "the shared base is under the limit again" 'b.index.entryCount === 45 && !("partial" in b.index)'
# An embedder that fails leaves the document stored and found by words.
stub_mode fail
printf 'Stored while the embedder was down.\n' > "${TEMP_RUNTIME}/down.txt"
doc '"while-down.txt"' "${TEMP_RUNTIME}/down.txt"
expect 201 "upload to the shared base while the embedder is down" POST "${DOCS}" "${REQ}"
DOWN_ID="$(field 'b.document.id')"
wait_docs ready
body_check "shared: embedder down" 'b.index.state === "ready" && /embedder failed/.test(b.index.message) && b.documents.length === 7 && b.index.entryCount === 46 && /matching words/.test(b.index.message)'
stub_mode ok
expect 200 "remove the document stored while the embedder was down" DELETE "${DOCS}/${DOWN_ID}"
wait_docs ready 60
for n in 1 2 3 4 5; do
  expect 200 "remove shared batch ${n}" DELETE "${DOCS}/$(field "b.documents.find((d) => d.title === \"shared-batch-${n}.txt\").id")"
  expect 200 "list between removals" GET "${DOCS}"
done
wait_docs ready 60
body_check "back to the one document" 'b.documents.length === 1 && b.index.entryCount === 40'
echo "shared: index runs, the limit of parts and a failing embedder ok"

# Remove: the fact is gone from the next owner turn. The emptied knowledge base stays, with no index.
for id in doc-000000000-000000000000 ..%2Fkb.json kb.json %00 %ff "${OPS_ID}.md" "DOC-000000000-000000000000"; do expect 404 "shared: remove with the id ${id}" DELETE "${DOCS}/${id}" "" not_found; done
# Dots alone are taken out of the path before any route sees it.
expect 404 "shared: remove with the id %2e%2e" DELETE "${DOCS}/%2e%2e"
[[ -f "${KBS}/documents/kb.json" ]] || fail "a removal with a path as its id removed kb.json"
expect 200 "remove the document" DELETE "${DOCS}/${OPS_ID}"
show "DELETE"
body_check "the removal's answer" 'b.ok === true && JSON.stringify(b.removed) === JSON.stringify({ id: process.env.OPS_ID }) && JSON.stringify(b.index) === JSON.stringify({ state: "indexing" }) && JSON.stringify(Object.keys(b).sort()) === JSON.stringify(["index", "ok", "removed"])'
[[ ! -e "${KBS}/documents/sources/${OPS_ID}.md" ]] || fail "the removed document is still on disk"
wait_docs ready
show "GET after removing the last document"
body_check "an emptied shared knowledge base" 'b.exists === true && b.documents.length === 0 && b.index.state === "ready" && b.index.entryCount === 0 && !("message" in b.index)'
[[ -f "${KBS}/documents/kb.json" && -d "${KBS}/documents/sources" ]] || fail "removing the last document removed the knowledge base"
[[ ! -e "${KBS}/documents/index.json" && ! -e "${KBS}/documents/vectors.json" ]] || fail "removing the last document left its index behind"
ask conv-shared-removed "${PERSONA_QUESTION}"
in_prompt "${HOST_KB_FACT}" || fail "control: the other shared knowledge base is no longer recalled"
in_prompt "${SHARED_FACT}" && fail "a removed document's fact is still recalled: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "Operations Manual" && fail "a removed document is still cited"
expect 404 "remove it twice" DELETE "${DOCS}/${OPS_ID}" "" not_found
expect 200 "the knowledge base list with documents emptied" GET "/admin/knowledgebases"
body_check "the emptied one is still listed" 'b.knowledgebases.find((k) => k.id === "documents").indexed === false && b.knowledgebases.find((k) => k.id === "documents").entryCount === 0'
./scripts/mindstone kb list > "${TEMP_RUNTIME}/cli.txt" 2>&1 || fail "mindstone kb list failed with documents emptied: $(cat "${TEMP_RUNTIME}/cli.txt")"
# It takes documents again, and they are recalled again.
doc '"Operations Manual.txt"' "${TEMP_RUNTIME}/operations.txt"
expect 201 "upload again after emptying" POST "${DOCS}" "${REQ}"
wait_docs ready 60
ask conv-shared-again "${SHARED_QUESTION}"
in_prompt "${SHARED_FACT}" || fail "a document uploaded after emptying is not recalled"
same_gateway "after removal and a second upload"
[[ "$(cd "${KBS}/handmade" && find . -type f | sort | xargs cksum)" == "${HANDMADE_SUM}" ]] || fail "the other shared knowledge base was changed"
echo "shared: remove ok"

# Links: documents, kb.json, sources or a file under sources as a link is refused, and nothing is written through it.
mv "${KBS}/documents" "${DATA}/documents-aside"
OUTSIDE="${DATA}/outside-shared"
mkdir -p "${OUTSIDE}/kb/sources" "${OUTSIDE}/sources"
printf '%s' '{"name":"Outside"}' > "${OUTSIDE}/kb/kb.json"
printf '%s' '{"name":"Outside catalog"}' > "${OUTSIDE}/kb.json"
printf '# Outside\n\nOutside text.\n' > "${OUTSIDE}/elsewhere.md"
outside_sum() { (cd "${OUTSIDE}" && find . | sort && find . -type f | sort | xargs cksum); }
OUTSIDE_BEFORE="$(outside_sum)"
refused_link() { # refused_link <what> [also GET: 1]
  doc '"through.md"' "${TEMP_RUNTIME}/small.txt"
  expect 422 "upload with $1" POST "${DOCS}" "${REQ}" invalid_knowledgebase
  expect 422 "list with $1" GET "${DOCS}" "" invalid_knowledgebase
  expect 422 "remove with $1" DELETE "${DOCS}/${OPS_ID}" "" invalid_knowledgebase
  [[ "$(outside_sum)" == "${OUTSIDE_BEFORE}" ]] || fail "$1: something was written or removed through a link: $(outside_sum)"
  if find "${KBS}" "${OUTSIDE}" -name 'doc-*' | grep -q .; then fail "$1: a document was stored: $(find "${KBS}" "${OUTSIDE}" -name 'doc-*')"; fi
}
ln -s "${OUTSIDE}/kb" "${KBS}/documents"
refused_link "documents as a link"
rm "${KBS}/documents"
mkdir "${KBS}/documents"
printf '%s' '{"name":"Documents"}' > "${KBS}/documents/kb.json"
ln -s "${OUTSIDE}/sources" "${KBS}/documents/sources"
refused_link "sources as a link"
rm "${KBS}/documents/sources" "${KBS}/documents/kb.json"
mkdir "${KBS}/documents/sources"
ln -s "${OUTSIDE}/kb.json" "${KBS}/documents/kb.json"
refused_link "kb.json as a link"
rm "${KBS}/documents/kb.json"
printf '%s' '{"name":"Documents"}' > "${KBS}/documents/kb.json"
ln -s "${OUTSIDE}/elsewhere.md" "${KBS}/documents/sources/linked.md"
refused_link "a linked file under sources"
rm "${KBS}/documents/sources/linked.md"
ln -s "${OUTSIDE}/kb.json" "${KBS}/documents/index.json"
refused_link "index.json as a link"
rm "${KBS}/documents/index.json"
# A kb.json that can't be read, or names another id; documents as a file.
printf '%s' '{not json' > "${KBS}/documents/kb.json"
refused_link "a kb.json that is not JSON"
printf '%s' '{"id":"elsewhere","name":"Documents"}' > "${KBS}/documents/kb.json"
refused_link "a kb.json that names another id"
rm "${KBS}/documents/kb.json"
refused_link "no kb.json"
rm -r "${KBS}/documents"
printf 'not a folder' > "${KBS}/documents"
refused_link "documents as a file"
rm "${KBS}/documents"
# A folder under another spelling, where the file system ignores case.
mkdir -p "${KBS}/Documents/sources"
printf '%s' '{"name":"Documents"}' > "${KBS}/Documents/kb.json"
if [[ -d "${KBS}/documents" ]]; then refused_link "documents under another spelling"; fi
rm -r "${KBS}/Documents"
# The checks above can fail: with a real folder and a kb.json of its own, the same upload is stored.
mkdir -p "${KBS}/documents/sources"
printf '%s' '{"name":"Documents"}' > "${KBS}/documents/kb.json"
doc '"through.md"' "${TEMP_RUNTIME}/small.txt"
expect 201 "control: the same upload into a real folder" POST "${DOCS}" "${REQ}"
wait_docs ready
rm -r "${KBS}/documents"
echo "shared: links ok"

# A knowledge base made on the host under the id documents: its hand-placed file is listed and kept,
# uploads go in beside it, and its kb.json is left as it is.
mkdir -p "${KBS}/documents/sources"
printf '%s' '{"name":"Team papers","version":"3","description":"Made on the host."}' > "${KBS}/documents/kb.json"
printf '# Hand placed\n\nThe cold store spare fuse is JASPER-6603-OAK.\n' > "${KBS}/documents/sources/hand.md"
HOST_CATALOG_SUM="$(cksum < "${KBS}/documents/kb.json")"
expect 200 "list a host-made documents knowledge base" GET "${DOCS}"
body_check "the hand-placed file is listed" 'b.exists === true && b.documents.length === 1 && b.documents[0].id === "hand.md" && b.documents[0].uploaded === false && b.index.state === "error" && /Adding or removing a document indexes it again/.test(b.index.message)'
doc '"Operations Manual.txt"' "${TEMP_RUNTIME}/operations.txt"
expect 201 "upload into the host-made knowledge base" POST "${DOCS}" "${REQ}"
HOSTED_ID="$(field 'b.document.id')"
wait_docs ready 60
body_check "both are indexed" 'b.documents.length === 2 && b.documents.filter((d) => d.uploaded).length === 1 && b.documents.find((d) => d.id === "hand.md").parts === 1 && b.index.entryCount === 41'
for id in hand.md hand; do expect 409 "remove the hand-placed file as ${id}" DELETE "${DOCS}/${id}" "" not_uploaded; done
[[ -f "${KBS}/documents/sources/hand.md" ]] || fail "the hand-placed file was removed"
[[ "$(cksum < "${KBS}/documents/kb.json")" == "${HOST_CATALOG_SUM}" ]] || fail "the host-made kb.json was changed"
ask conv-shared-host "What is the cold store override phrase, and the cold store spare fuse?"
for text in "${SHARED_FACT}" "JASPER-6603-OAK" 'Knowledgebase "Team papers" (documents)'; do in_prompt "${text}" || fail "the host-made knowledge base: '${text}' is missing from the prompt"; done
expect 200 "remove the uploaded document from the host-made knowledge base" DELETE "${DOCS}/${HOSTED_ID}"
wait_docs ready 60
body_check "the hand-placed file stays indexed" 'b.documents.length === 1 && b.documents[0].id === "hand.md" && b.index.entryCount === 1'
# One that reads sources from outside its folder is left to the host.
printf '%s' '{"name":"Team papers","externalSources":[{"id":"wiki","type":"url","url":"https://example.com/wiki"}]}' > "${KBS}/documents/kb.json"
doc '"beside-a-url.txt"' "${TEMP_RUNTIME}/small.txt"
expect 422 "upload into a knowledge base that reads a URL" POST "${DOCS}" "${REQ}" "outside its folder"
if find "${KBS}/documents" -name 'doc-*' | grep -q .; then fail "an upload refused for outside sources was stored"; fi
same_gateway "at the end of the shared section"
echo "shared: a host-made knowledge base ok"

# Audit: ids and sizes for the shared base, with no persona; never the text, a title or a host path.
node -e '
  const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => JSON.parse(line));
  const fail = (message) => { console.error(message); process.exit(1); };
  const added = lines.find((l) => l.action === "kb_document_added" && l.document === process.env.OPS_ID);
  if (!added || added.userId !== "smoke-admin" || "persona" in added || added.knowledgebase !== "documents" || added.bytes !== Number(process.env.EXPECT_OPS) || added.titleLength !== "Operations Manual.txt".length) fail("the shared upload audit line is wrong: " + JSON.stringify(added));
  const removed = lines.find((l) => l.action === "kb_document_removed" && l.document === process.env.OPS_ID);
  if (!removed || removed.userId !== "smoke-admin" || "persona" in removed || removed.knowledgebase !== "documents" || removed.bytes !== Number(process.env.EXPECT_OPS)) fail("the shared removal audit line is wrong: " + JSON.stringify(removed));
  if (!lines.some((l) => l.action === "kb_reindexed" && l.userId === "gateway" && l.knowledgebase === "documents" && !("persona" in l) && l.entries === 40 && l.vectors === "ready")) fail("no audit line for the shared background index");
  if (!lines.some((l) => l.action === "kb_reindexed" && l.knowledgebase === "documents" && l.entries === 0 && l.vectors === "none")) fail("no audit line for the emptied shared index");
  if (lines.some((l) => /^persona_kb_/.test(l.action ?? ""))) fail("a shared document was audited as a persona document");
  for (const reason of ["unsupported_type", "too_large", "empty_document", "not_text", "invalid_document", "unsupported_kind", "document_exists", "not_uploaded", "not_found", "invalid_knowledgebase"]) {
    if (!lines.some((l) => l.action === "refused" && l.reason === reason && l.knowledgebase === "documents")) fail("no audit line for a shared refusal: " + reason);
  }
  if (lines.filter((l) => l.action === "refused" && l.status === 403 && l.path === "/admin/knowledgebases/documents/sources").length < 2) fail("the regular user was not audited on the shared base");
' "${AUDIT}"
for text in "${SHARED_FACT}" "Operations Manual" "shared-batch" "Many Sections" "Plain text" "JASPER" "${RUNTIME_NAME}" "outside-shared"; do
  grep -qF -- "${text}" "${AUDIT}" && fail "the shared audit log holds '${text}': $(grep -F -- "${text}" "${AUDIT}" | head -3)"
done
grep -qF "${OPS_ID}" "${AUDIT}" || fail "the shared audit log lacks a document id, so the check above proved nothing"
grep -qF -- "${RUNTIME_NAME}" "${SEEN}" && fail "a shared answer names a host path: $(grep -F -- "${RUNTIME_NAME}" "${SEEN}" | head -3)"
for text in "outside-shared" "/knowledgebases/documents/" "/sources/"; do grep -qF -- "${text}" "${SEEN}" && fail "a shared answer names a path: $(grep -F -- "${text}" "${SEEN}" | head -3)"; done
[[ "$(grep -c 'invalid_knowledgebase' "${SEEN}")" -ge 27 ]] || fail "the link refusals were not recorded, so the check above proved nothing"
echo "shared: audit ok"


# --- 8. Earlier chats, and a fresh install with no embedding provider: recall by words, restarts, removal at once.
start_fresh_gateway() {
  ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway-fresh.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  fail "the gateway did not start again: $(tail -20 "${TEMP_RUNTIME}/gateway-fresh.log")"
}
stop_gateway() { kill "$@" "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; }
node -e '
  const fs = require("fs");
  const dir = process.argv[1];
  const filler = (n, sentences) => Array.from({ length: sentences }, (_, s) => `Section ${n}.${s} covers vendor onboarding for the depot, and staff review the returns checklist each Monday.`).join(" ");
  const pages = ["Page 1", ...Array.from({ length: 20 }, (_, n) => filler(n, 9)), "Page 2", filler(30, 9), `${filler(31, 4)} The warranty period is 18 months from the date of delivery, and claims go to the Dunmore service desk. ${filler(32, 4)}`, ...Array.from({ length: 8 }, (_, n) => filler(40 + n, 9))];
  fs.writeFileSync(`${dir}/q-handbook.txt`, `${pages.join("\n\n")}\n`);
  fs.writeFileSync(`${dir}/q-guide.md`, ["# Depot Guide", "Intro text about the depot.", "## Access", "- Badge readers are at every door\n- The visitor wifi password is PELICAN-4471\n- Report lost badges", "## Rates", "| Service | Price |\n|---|---|\n| Express pallet | 42 euros |\n| Standard pallet | 17 euros |", "## Scripts", "```bash\n# not a heading\nrestart-conveyor --line 7 --code ZEBRA99\n```", "## Leave", "Staff have 20 days of paid leave per year."].join("\n\n") + "\n");
  fs.writeFileSync(`${dir}/q-japanese.txt`, "倉庫の運用規則について説明します。\n\n保証期間は納品日から十八ヶ月です。申請はダンモアのサービス窓口で受け付けます。\n\n夜勤は二十二時十五分に始まります。\n");
  fs.writeFileSync(`${dir}/q-arabic.txt`, "قواعد تشغيل المستودع.\n\nمدة الضمان ثمانية عشر شهرا من تاريخ التسليم.\n\nتبدأ المناوبة الليلية في الساعة العاشرة والربع.\n");
  fs.writeFileSync(`${dir}/q-french.txt`, "Règles du dépôt.\n\nLa durée de la garantie est de dix-huit mois à compter de la livraison.\n\nLe café est gratuit pour les employés.\n");
  const trees = ["ALDER", "BIRCH", "CEDAR", "DOGWOOD", "ELM", "FIR", "GINKGO", "HAZEL", "IVY", "JUNIPER"];
  fs.writeFileSync(`${dir}/q-lockers.txt`, trees.map((tree, n) => `${"Lockers are checked weekly by the site team and resealed after every inspection round. ".repeat(10)}The locker ${n + 1} combination is LOCK-${tree}.`).join("\n\n") + "\n");
  fs.writeFileSync(`${dir}/q-restart-a.txt`, "The spare forklift key is in cabinet QUARTZ-8812.\n");
  fs.writeFileSync(`${dir}/q-restart-b.txt`, "The generator fuel card is held at desk ONYX-3306.\n");
  fs.writeFileSync(`${dir}/q-later.txt`, "A note added later.\n");
  const note = (n) => Array.from({ length: 11 }, (_, s) => `Note ${n}.${s} says which team opens the yard gate, and who signs the visitor sheet at the desk.`).join(" ");
  fs.writeFileSync(`${dir}/q-staff.txt`, [note(0), note(1), `${note(2).slice(0, 700)} An employee who refers a successful hire is paid a bonus of $750.`, note(3), note(4)].join("\n\n") + "\n");
  fs.writeFileSync(`${dir}/q-fail-a.txt`, "The pallet wrap is stored in bay CORAL-1175.\n");
  fs.writeFileSync(`${dir}/q-fail-b.txt`, "The dock radio is charged at point AMBER-2290.\n");
' "${TEMP_RUNTIME}"
put() { # put <title as a JSON string> <file>: upload to the shared base; the id lands in PUT_ID
  doc "$1" "${TEMP_RUNTIME}/$2"
  expect 201 "upload $2" POST "${DOCS}" "${REQ}"
  PUT_ID="$(field 'b.document.id')"
}
conversation=0
recalled() { # recalled <label> <question> <fact> <citation>: both are in the prompt of a new conversation
  conversation=$(( conversation + 1 ))
  ask "conv-quality-${conversation}" "$2"
  in_prompt "$3" || fail "$1: '$3' is missing from the prompt for '$2': $(head -c 2500 "${TEMP_RUNTIME}/prompt.txt")"
  in_prompt "$4" || fail "$1: the citation '$4' is missing from the prompt for '$2': $(head -c 2500 "${TEMP_RUNTIME}/prompt.txt")"
  echo "    recall | $1 | $2 | ${EMBEDDER_NOTE} | yes | $4"
}
nothing() { # nothing <label> <question>: no knowledge base text is in the prompt of a new conversation
  conversation=$(( conversation + 1 ))
  ask "conv-quality-${conversation}" "$2"
  in_prompt "Reference material (not memory)" && fail "$1: '$2' recalled a document: $(head -c 2500 "${TEMP_RUNTIME}/prompt.txt")"
  echo "    recall | $1 | $2 | ${EMBEDDER_NOTE} | nothing | -"
}
quality() {
  recalled "warranty on page two" "How long is the warranty period?" "The warranty period is 18 months from the date of delivery" "- Handbook.txt (part "
  recalled "paid leave, same words" "How many days of paid leave do staff have?" "20 days of paid leave" "- Depot Guide.md § Leave"
  recalled "wifi in a list" "What is the visitor wifi password?" "PELICAN-4471" "- Depot Guide.md § Access"
  recalled "pallet in a table" "How much is an express pallet?" "Express pallet | 42 euros" "- Depot Guide.md § Rates"
  recalled "conveyor in a code block" "What code restarts conveyor line 7?" "restart-conveyor --line 7 --code ZEBRA99" "- Depot Guide.md § Scripts"
  # The Japanese part holds 5 of the question's 12 pairs: under half, and the best part found by words, so
  # it has a slot of its own, with the stub too (which gives chats and other parts the best score by meaning).
  recalled "Japanese" "保証期間はどのくらいですか？" "保証期間は納品日から十八ヶ月です" "source: 倉庫規則.txt"
  recalled "Arabic" "ما هي مدة الضمان؟" "مدة الضمان ثمانية عشر شهرا" "source: qawaid.txt"
  # The French document is removed before the run with the embedding stub.
  if [[ "${EMBEDDER_NOTE}" == "no embedder" ]]; then recalled "French" "Quelle est la durée de la garantie ?" "dix-huit mois" "source: regles.txt"; fi
  recalled "locker 10" "What is the locker 10 combination?" "The locker 10 combination is LOCK-JUNIPER." "- Lockers.txt (part 10 of 10): "
  # The part that names locker 10 comes before any other locker's.
  [[ "$(grep -o 'LOCK-[A-Z]*' "${TEMP_RUNTIME}/prompt.txt" | head -1)" == "LOCK-JUNIPER" ]] || fail "locker 10 is not the first locker recalled: $(grep -o 'LOCK-[A-Z]*' "${TEMP_RUNTIME}/prompt.txt" | tr '\n' ' ')"
  # By words alone. The stub gives every text but a few the same vector, so by meaning it finds a document for any question.
  if [[ "${EMBEDDER_NOTE}" == "no embedder" ]]; then
    nothing "xylophones" "Tell me about xylophones"
    nothing "chess olympiad" "Who won the 1987 chess olympiad in Dubai?"
  fi
}
# Earlier chats that repeat the question's words do not push the document out of the prompt.
pressure() { # pressure <label>: ten paraphrases in ten conversations, then the question in a new one
  local n=0
  # Each holds every word of the question that counts, so as a chat it matches the question at least as well as the part does.
  for paraphrase in "Is the warranty period long?" "How long does the warranty period run?" "The warranty period: how long?" "How long a warranty period do we get?" "The warranty period is how long exactly?" "Say how long the warranty period lasts" "How long was the warranty period again?" "Any idea how long the warranty period is?" "The warranty period, how long, please?" "How long should the warranty period be?"; do
    n=$(( n + 1 ))
    ask "conv-pressure-$1-${n}" "${paraphrase}"
  done
  ask "conv-pressure-$1-final" "How long is the warranty period?"
  in_prompt "The warranty period is 18 months from the date of delivery" || fail "after ten earlier chats ($1): the fact is no longer in the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
  in_prompt "- Handbook.txt (part " || fail "after ten earlier chats ($1): the citation is no longer in the prompt"
  [[ "$(grep -c 'The warranty period is 18 months from the date of delivery' "${TEMP_RUNTIME}/prompt.txt")" == 1 ]] || fail "after ten earlier chats ($1): the part is in the prompt more than once"
  echo "    recall | ten paraphrases first | How long is the warranty period? | ${EMBEDDER_NOTE} | yes | - Handbook.txt (part ...)"
}
# With the embedding stub first, on section 7's runtime (its knowledge bases removed; no restart): earlier
# chats are found by meaning as well as the document is, and the part found by words keeps its slot.
rm -rf "${KBS}"
EMBEDDER_NOTE="embedding stub"
put '"Handbook.txt"' q-handbook.txt
wait_docs ready 60
body_check "the handbook is indexed and embedded" 'b.index.state === "ready" && !("message" in b.index) && b.documents[0].parts > 20'
pressure stub
echo "shared: earlier chats with the embedding stub ok"

# A runtime of its own that never had an embedding provider.
stop_gateway
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/plain"
export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent"
export CAPTURE="${MINDSTONE_AGENT_RUNTIME_DIR}/capture.jsonl"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init-plain.log"
DATA="${MINDSTONE_AGENT_RUNTIME_DIR}/mindstone"
AUDIT="${DATA}/admin/audit.jsonl"
KBS="${DATA}/knowledgebases"
python3 - <<'PY_PLAIN'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "KBU_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "KBU_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "kbupload", "captureFile": os.environ["CAPTURE"]}}
assert "embeddingProvider" not in c.get("memory", {}), "the fresh config already sets an embedding provider"
p.write_text(json.dumps(c, indent=2) + "\n")
PY_PLAIN
start_fresh_gateway
put '"Handbook.txt"' q-handbook.txt
put '"Depot Guide.md"' q-guide.md
put '"倉庫規則.txt"' q-japanese.txt
put '"qawaid.txt"' q-arabic.txt
put '"regles.txt"' q-french.txt
FRENCH_ID="${PUT_ID}"
put '"Lockers.txt"' q-lockers.txt
wait_docs ready 60
# Nothing is wrong: the documents are indexed and found by words, so the state is ready, and the message says what is missing.
body_check "no embedding provider: ready, with a message" 'b.index.state === "ready" && b.documents.length === 6 && b.documents.every((d) => d.parts >= 1) && /can be found by matching words, but not by meaning: no embedding provider is set up\.$/.test(b.index.message) && !("partial" in b.index)'
[[ ! -e "${KBS}/documents/vectors.json" ]] || fail "an index with no embedder has vectors"
EMBEDDER_NOTE="no embedder"
quality
# Matching by words is literal: a question in other words than the document's finds nothing without an embedder.
nothing "vacation, other words than the document's" "How much vacation do I get?"
pressure words
# A part that holds under half of the question's words: the best one has a slot of its own from a quarter
# of them. Here it holds one of three ("bonus"), and eight earlier chats hold "referral" and "bonus".
put '"Staff Notes.txt"' q-staff.txt
STAFF_ID="${PUT_ID}"
wait_docs ready 60
for n in 1 2 3 4 5 6 7 8; do ask "conv-bonus-${n}" "what is the referral bonus"; done
ask conv-bonus-final "How much is the referral bonus?"
in_prompt 'An employee who refers a successful hire is paid a bonus of $750.' || fail "after eight earlier chats: the part that holds a third of the question's words is not in the prompt: $(head -c 3000 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "- Staff Notes.txt (part 3 of 5): " || fail "after eight earlier chats: the citation of the part is not in the prompt"
echo "    recall | eight chats first, a part with a third of the words | How much is the referral bonus? | ${EMBEDDER_NOTE} | yes | - Staff Notes.txt (part 3 of 5)"
expect 200 "remove the staff notes" DELETE "${DOCS}/${STAFF_ID}"
wait_docs ready 60
echo "shared: recall by words with no embedding provider ok"

# A run that fails for a reason the state does not show (here the audit file cannot be written once the
# index is made): the message says how to try again, and the next upload runs at once, inside the five
# minutes in which the document list queues no run of its own.
runs_before="$(shared_runs)"
put '"fail-a.txt"' q-fail-a.txt
FAIL_A_ID="${PUT_ID}"
mv "${AUDIT}" "${AUDIT}.kept" && mkdir "${AUDIT}"
wait_docs error 30
rmdir "${AUDIT}" && mv "${AUDIT}.kept" "${AUDIT}"
body_check "a failed run says how to try again" 'b.index.state === "error" && b.index.message === "Indexing failed. Add or remove a document to try again; if it keeps failing, the gateway log has the reason."'
grep -q 'indexing knowledge base documents after an upload failed' "${TEMP_RUNTIME}/gateway-fresh.log" || fail "the gateway log does not have the reason for the failed run"
expect 200 "list again after a failed run" GET "${DOCS}"
body_check "the list queues no run of its own after a failed one" 'b.index.state === "error" && /^Indexing failed\. Add or remove a document to try again/.test(b.index.message)'
put '"fail-b.txt"' q-fail-b.txt
FAIL_B_ID="${PUT_ID}"
wait_docs ready 60
body_check "the upload after a failed run indexed both documents" 'b.documents.length === 8 && b.documents.find((d) => d.title === "fail-a.txt").parts === 1 && b.documents.find((d) => d.title === "fail-b.txt").parts === 1 && /no embedding provider/.test(b.index.message)'
[[ "$(( $(shared_runs) - runs_before ))" == 1 ]] || fail "the upload after a failed run caused $(( $(shared_runs) - runs_before )) recorded index runs, expected 1"
ask conv-after-failed-run "Where is the dock radio charged?"
in_prompt "AMBER-2290" || fail "a document uploaded after a failed run is not recalled"
expect 200 "remove the first document of the failed run" DELETE "${DOCS}/${FAIL_A_ID}"
expect 200 "remove the second document of the failed run" DELETE "${DOCS}/${FAIL_B_ID}"
wait_docs ready 60
body_check "back to six documents" 'b.documents.length === 6'
echo "shared: a failed run and its retry ok"

# A stop between an upload and its index run: the document is indexed once the gateway is back, with no further upload.
runs_before="$(shared_runs)"
put '"restart-a.txt"' q-restart-a.txt
stop_gateway -9
node -e 'const i=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (i.entries.some((e) => e.sourcePath === process.argv[2] + ".md")) { console.error("the run finished before the stop, so the check below proves nothing"); process.exit(1); }' "${KBS}/documents/index.json" "${PUT_ID}"
start_fresh_gateway
expect 200 "list after a restart inside the quiet period" GET "${DOCS}"
body_check "the list after a restart queues the run" 'b.index.state === "indexing" && b.documents.length === 7'
wait_docs ready 60
body_check "indexed after the restart" 'b.documents.find((d) => d.title === "restart-a.txt").parts === 1 && /no embedding provider/.test(b.index.message)'
[[ "$(( $(shared_runs) - runs_before ))" == 1 ]] || fail "the restart caused $(( $(shared_runs) - runs_before )) index runs, expected 1"
ask conv-restart-a "Where is the spare forklift key?"
in_prompt "QUARTZ-8812" || fail "a document uploaded just before a restart is not recalled"
in_prompt "source: restart-a.txt" || fail "a document uploaded just before a restart is not cited"
# The same with nobody asking for the list: the gateway queues the run when it starts.
put '"restart-b.txt"' q-restart-b.txt
RESTART_B_ID="${PUT_ID}"
stop_gateway -9
start_fresh_gateway
found=""
for n in $(seq 1 30); do
  ask "conv-restart-b-${n}" "Where is the generator fuel card held?"
  if in_prompt "ONYX-3306"; then found=1; break; fi
  sleep 0.5
done
[[ -n "${found}" ]] || fail "a document uploaded just before a restart is not indexed until the list is asked for"
# A stored document changed on the host: the list queues one run. Asked again at once, it does not queue another.
runs_before="$(shared_runs)"
sleep 1.1
touch "${KBS}/documents/sources/${RESTART_B_ID}.md"
expect 200 "list after a document changed on the host" GET "${DOCS}"
body_check "the list queues a run for a changed document" 'b.index.state === "indexing"'
wait_docs ready 60
sleep 1.1
touch "${KBS}/documents/sources/${RESTART_B_ID}.md"
for _ in 1 2 3; do
  expect 200 "list soon after a run the list queued" GET "${DOCS}"
  body_check "no second run from the list within its wait" 'b.index.state === "error" && /Some documents are not in the index yet, or changed after it was made\. Adding or removing a document indexes it again\./.test(b.index.message)'
done
sleep 2
[[ "$(( $(shared_runs) - runs_before ))" == 1 ]] || fail "the list queued $(( $(shared_runs) - runs_before )) runs for a changed document, expected 1"
echo "shared: restarts ok"

# Removal at once: asked with no wait, the removed document is not in the prompt, and the others still are.
expect 200 "remove the French document" DELETE "${DOCS}/${FRENCH_ID}"
ask conv-removed-at-once "Quelle est la durée de la garantie ?"
in_prompt "source: regles.txt" && fail "a removed document is still recalled right after its removal: $(head -c 2500 "${TEMP_RUNTIME}/prompt.txt")"
in_prompt "La durée de la garantie est de dix-huit mois à compter de la livraison." && fail "a removed document's text is still in the prompt right after its removal"
node -e 'const i=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (!i.entries.some((e) => e.sourcePath === process.argv[2] + ".md")) { console.error("the index run finished before the question, so the check above proved nothing"); process.exit(1); }' "${KBS}/documents/index.json" "${FRENCH_ID}"
ask conv-removed-at-once-kept "What is the visitor wifi password?"
in_prompt "PELICAN-4471" || fail "the documents that were kept are not recalled right after a removal"
wait_docs ready 60
body_check "after the removal" 'b.documents.length === 7 && !b.documents.some((d) => d.title === "regles.txt")'
echo "shared: removal at once ok"

# With an embedding provider set up later: the state says how to embed the documents, in words the Console offers.
stop_gateway
set_config 'c.setdefault("memory", {})["embeddingProvider"] = "ollama:kbupload-stub"'
stub_mode ok
start_fresh_gateway
expect 200 "list with an embedder set up after the documents were indexed" GET "${DOCS}"
body_check "not embedded yet, in the shared wording" 'b.index.state === "ready" && b.index.message === "The documents are stored and can be found by matching words, but not by meaning: they are not embedded yet. Add or remove a document to embed them."'
put '"later.txt"' q-later.txt
wait_docs ready 60
body_check "embedded once a document is added" 'b.index.state === "ready" && !("message" in b.index) && b.documents.length === 8'
[[ -f "${KBS}/documents/vectors.json" ]] || fail "the documents were not embedded"
EMBEDDER_NOTE="embedding stub"
quality
echo "shared: recall with the embedding stub ok"

if [[ -n "${ONLY}" ]]; then
  # Sections 7 and 8 alone: said plainly, and the exit status is 1 like any run that did not reach the pass line.
  echo "KB upload smoke: sections 7 and 8 alone reached their end (a partial run; not a pass of this smoke)"
  exit 1
fi
smoke_passed=1
echo "KB upload smoke passed"
