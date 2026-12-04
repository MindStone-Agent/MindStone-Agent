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
#      none, leaves the document stored and the state "error"
#   6. audit lines carry ids and sizes, never the text, a title or a host path
# Binds stub port base+60 and gateway port base+61. Synthetic strings only.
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

printf '%s' '{"id":"handbook","name":"Handbook"}' > "${REQ}"
expect 201 "create the KB" POST "${KB}" "${REQ}"

# --- 2. An empty KB: nothing listed, ready, and the limits.
expect 200 "list an empty KB" GET "${KB}/handbook/sources"
body_check "empty KB" 'b.documents.length === 0 && b.index.state === "ready" && b.index.entryCount === 0 && Array.isArray(b.sources.text) && Array.isArray(b.sources.urls)'
body_check "limits" 'b.limits.maxDocumentBytes === 5 * 1024 * 1024 && b.limits.maxDocuments === 200 && b.limits.maxTotalBytes === 20 * 1024 * 1024 && b.limits.maxRequestBytes === 12 * 1024 * 1024 && b.limits.maxTitleChars === 120 && JSON.stringify(b.limits.acceptedTypes) === JSON.stringify([".md", ".txt"])'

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
for text in "${MD_FACT}" "${TXT_FACT}" "source: Site Handbook.md" "source: dock-notes.txt" "- dock-notes.txt: " "- Site Handbook.md: "; do in_prompt "${text}" || fail "chat: '${text}' is missing from the prompt: $(cat "${TEMP_RUNTIME}/prompt.txt")"; done
in_prompt "- ${TXT_ID}" && fail "a citation names the generated file name"
in_prompt "source: doc-" && fail "the recall text names a generated file name as the source"
echo "upload, list, index and recall ok"

# --- 3. Remove.
expect 200 "remove the .txt" DELETE "${KB}/handbook/sources/${TXT_ID}"
body_check "remove answer" 'b.removed.id === process.env.TXT_ID && b.index.state === "indexing"'
[[ ! -e "${SOURCES}/${TXT_ID}.md" ]] || fail "the removed document is still on disk"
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
upload 409 "upload to a KB with 20 MB of documents" heavy '"one-more.md"' "${TEMP_RUNTIME}/small.txt" knowledgebase_full

# Size. A document over 5 MiB in a request under the request limit is refused by its own size.
node -e 'require("fs").writeFileSync(process.argv[1], "a".repeat(5 * 1024 * 1024))' "${TEMP_RUNTIME}/exact.txt"
node -e 'require("fs").writeFileSync(process.argv[1], "a".repeat(5 * 1024 * 1024 + 1))' "${TEMP_RUNTIME}/over.txt"
upload 413 "a document one byte over the limit" handbook '"over.txt"' "${TEMP_RUNTIME}/over.txt" '"code": "too_large"'
grep -qF '5 MB' "${BODY}" || fail "the size refusal does not state the limit: $(cat "${BODY}")"
printf '%s' '{"id":"sizes"}' > "${REQ}"
expect 201 "create a KB for sizes" POST "${KB}" "${REQ}"
upload 201 "a document exactly at the limit" sizes '"exact.txt"' "${TEMP_RUNTIME}/exact.txt"
body_check "its size" 'b.document.size === 5 * 1024 * 1024'
wait_state sizes ready 60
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
gate() { # gate <want> <what> <method> <path> <headers...>
  local want="$1" what="$2" method="$3" path="$4"; shift 4
  local got
  if [[ "${method}" == POST ]]; then got="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "$@" -H 'content-type: application/json' --data-binary "@${REQ}" "${BASE}${path}")"; else got="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" "$@" "${BASE}${path}")"; fi
  { echo "--- gate ${method} ${got}"; cat "${BODY}"; echo; } >> "${SEEN}"
  [[ "${got}" == "${want}" ]] || fail "${what}: expected ${want}, got ${got}: $(cat "${BODY}")"
}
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
wait_state down error
body_check "embedder down" 'b.documents.length === 1 && b.documents[0].title === "kept.txt" && b.index.entryCount === 1 && /matching words/.test(b.index.message) && /embedder failed/.test(b.index.message)'
grep -q 'stub embedder is down' "${BODY}" && fail "the state repeats the embedder's own error: $(cat "${BODY}")"
stub_mode ok
set_config 'del c["memory"]["embeddingProvider"]'
printf 'Second file.\n' > "${TEMP_RUNTIME}/second.txt"
upload 201 "upload with no embedder set up" down '"second.txt"' "${TEMP_RUNTIME}/second.txt"
wait_state down error
body_check "no embedder" 'b.documents.length === 2 && b.index.entryCount === 2 && /no embedding provider is set up/.test(b.index.message)'
set_config 'c["memory"]["embeddingProvider"] = "ollama:kbupload-stub"'
printf 'Third file.\n' > "${TEMP_RUNTIME}/third.txt"
upload 201 "upload once the embedder is back" down '"third.txt"' "${TEMP_RUNTIME}/third.txt"
wait_state down ready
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

smoke_passed=1
echo "KB upload smoke passed"
