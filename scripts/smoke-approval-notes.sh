#!/usr/bin/env bash
# Approval-notes smoke (#307, after #272 and #298): the notes at the end of an owner's reply (where
# to approve, why a proposal wasn't saved) are the runtime's, said from the turn's state. A copy the
# model wrote itself, read from earlier replies that ended with one, is taken out first.
#   - the persona cap is full: a reply with a persona block and a copied Approvals line ends with
#     the cap line and no Approvals line, streamed and not
#   - a copied Approvals line, or a copied cap line, with nothing proposed: no note at all
#   - a sentence close to the line but not the line, and the line quoted in a code block, stay
#   - a copied line in the middle of a streamed reply goes, and the text after it stays
#   - a refusal note is closed by its first ".)": the model's text after it in the same paragraph
#     stays; a copied refusal note with its reason, and a copied note split over two lines, go
#   - every streamed case runs with 7- and 1-character chunks, and what was shown is the stored
#     reply (the gateway logs no divergence); a fixed-seed fuzz of the stream filter (1000 replies)
#   - mixed turn (persona capped, skill recorded): the cap line, then one cue, on the Console
#     (streamed and not), the CLI and a connector owner turn (stored and sent)
#   - the notes stay out of what reaches the model later: transcript recall indexing, and the
#     messages a route builds from the transcript
# A stub OpenAI-compatible provider on base+65 answers Pi with the text in a control file; the
# gateway is on base+64. Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-approval-notes-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 64))"
STUB_PORT="$((SMOKE_PORT_BASE + 65))"
cleanup() {
  for pid in "${gateway_pid:-}" "${stub_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Approval-notes smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

URL="http://127.0.0.1:${GATEWAY_PORT}"
OUT="${TEMP_RUNTIME}/out"
REPLY_FILE="${TEMP_RUNTIME}/reply.txt"
mkdir -p "${OUT}" "${TEMP_RUNTIME}/stub-pi-agent"
fail() { echo "FAIL: $*" >&2; echo "--- gateway log tail ---" >&2; tail -n 25 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

APPROVALS_NOTE='(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)'
TERMINAL_NOTE='(Waiting for your approval: run `mindstone approvals list`, or open Approvals in the MindStone Console.)'
CONNECTOR_NOTE='(Waiting for your approval: open Approvals in the MindStone Console.)'
CAP_NOTE="(The persona proposal wasn't saved: too many persona proposals, or proposed skills, workflows or knowledge bases, are already waiting on the Approvals page. Approve or reject those first.)"

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["channels"] = {"loopback": {"enabled": True, "allowedSenders": ["owner"], "ownerSenders": ["owner"], "pollMs": 100}}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: streams whatever the control file holds, CHUNK_FILE's number of characters at a time.
CHUNK_FILE="${TEMP_RUNTIME}/chunk.txt"
echo 7 >"${CHUNK_FILE}"
STUB_PORT="${STUB_PORT}" REPLY_FILE="${REPLY_FILE}" CHUNK_FILE="${CHUNK_FILE}" node -e '
const fs = require("fs");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
require("http").createServer((req, res) => {
  req.on("data", () => {});
  req.on("end", async () => {
    const text = fs.readFileSync(process.env.REPLY_FILE, "utf8");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "" }, null));
    const size = Number(fs.readFileSync(process.env.CHUNK_FILE, "utf8")) || 7;
    for (let i = 0; i < text.length; i += size) { res.write(chunk({ content: text.slice(i, i + size) }, null)); await sleep(size === 1 ? 0 : 2); }
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/stub-pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${URL}/health" >/dev/null || fail "the gateway did not start"

# kinds KIND: how many recorded approval cards of that kind.
kinds() { node -e '
const fs = require("fs"); const p = process.argv[1];
const actions = fs.existsSync(p) ? JSON.parse(fs.readFileSync(p, "utf8")).actions : [];
process.stdout.write(String(actions.filter((a) => a.kind === process.argv[2]).length));' "${TEMP_RUNTIME}/mindstone/approvals/actions.json" "$1"; }

# turn NAME MODE: one Console (chat completions) owner turn; the reply text goes to ${OUT}/NAME.txt.
# MODE is json, stream (7-character chunks) or stream1 (1-character chunks). A streamed turn must
# show what is stored: the gateway logs a line when the two differ.
turn() {
  local mode="$2" diverged_before
  if [[ "${mode}" == stream1 ]]; then echo 1 >"${CHUNK_FILE}"; mode=stream; else echo 7 >"${CHUNK_FILE}"; fi
  diverged_before="$(grep -c "the streamed reply and the stored reply differ" "${TEMP_RUNTIME}/gateway.log" || true)"
  URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const [file, stream, conversation] = process.argv.slice(1);
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", stream: stream === "stream", messages: [{ role: "user", content: "Propose a persona for me." }] }), signal: AbortSignal.timeout(60000) });
if (response.status !== 200) { console.error("status " + response.status + ": " + (await response.text()).slice(0, 300)); process.exit(1); }
let text = "";
if (stream === "stream") {
  for (const block of (await response.text()).split("\n\n")) { const data = block.replace(/^data: /, ""); if (!data || data === "[DONE]") continue; text += JSON.parse(data).choices[0].delta.content ?? ""; }
} else text = (await response.json()).choices[0].message.content;
fs.writeFileSync(file, text);' "${OUT}/$1.txt" "${mode}" "conv-$1" || fail "turn $1 was not answered"
  [[ "$(grep -c "the streamed reply and the stored reply differ" "${TEMP_RUNTIME}/gateway.log" || true)" == "${diverged_before}" ]] || fail "turn $1 ($2): what was shown is not the stored reply: $(grep "the streamed reply and the stored reply differ" "${TEMP_RUNTIME}/gateway.log" | tail -1)"
}
# stored TEXT: the last stored assistant reply that carries TEXT.
stored() {
  CARRIES="$1" node --input-type=module -e '
import fs from "node:fs";
import path from "node:path";
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } }; walk(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone");
const texts = [];
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) { if (!line.trim()) continue; try { const e = JSON.parse(line); if (e.role === "assistant" && typeof e.text === "string" && e.text.includes(process.env.CARRIES)) texts.push(e.text); } catch {} }
process.stdout.write(texts.at(-1) ?? "");'
}
# expect NAME WANT WHAT: the reply of turn NAME is exactly WANT, and the stored reply is the same.
expect() {
  [[ "$(cat "${OUT}/$1.txt")" == "$2" ]] || fail "$3: got $(head -c 600 "${OUT}/$1.txt")"
}

persona_block() { printf '```mindstone-persona-proposal\n{"id":"%s","name":"%s","voice":"Plain and direct."}\n```' "$1" "$1"; }
skill_block() { printf '```mindstone-skill-proposal\n{"id":"%s","label":"Chat check","description":"Replies all systems nominal","instructions":"When the owner says chat check, reply: all systems nominal."}\n```' "$1"; }
SAID="Here is the persona you asked for."
PLAIN="Chat check is a phrase you can say to see that I answer."

# 0. Fill the persona cap: three persona proposals waiting.
for n in 1 2 3; do
  { printf '%s\n\n' "${SAID}"; persona_block "fill-${n}"; } >"${REPLY_FILE}"
  turn "fill-${n}" json
done
[[ "$(kinds persona_create)" == "3" ]] || fail "control: the persona cap was not filled ($(kinds persona_create) persona cards)"

# 1. Persona capped, the model copied the Approvals line: the cap line, no Approvals line.
for mode in stream stream1 json; do
  { printf '%s\n\n' "${SAID}"; persona_block "capped-${mode}"; printf '\n\n%s' "${APPROVALS_NOTE}"; } >"${REPLY_FILE}"
  turn "capped-${mode}" "${mode}"
  [[ "$(kinds persona_create)" == "3" ]] || fail "control: the capped persona (${mode}) was recorded"
  expect "capped-${mode}" "${SAID}"$'\n\n'"${CAP_NOTE}" "a capped persona turn with a copied Approvals line (${mode}) is not the cap line alone"
  [[ "$(stored "${CAP_NOTE}")" == "${SAID}"$'\n\n'"${CAP_NOTE}" ]] || fail "the stored capped reply (${mode}) is not the cap line alone: $(stored "${CAP_NOTE}" | head -c 400)"
done

# 2. Nothing proposed: a copied Approvals line, or a copied cap line, is taken out.
for mode in stream stream1 json; do
  printf '%s\n\n%s' "${PLAIN}" "${APPROVALS_NOTE}" >"${REPLY_FILE}"
  turn "copied-${mode}" "${mode}"
  expect "copied-${mode}" "${PLAIN}" "a copied Approvals line with nothing proposed (${mode}) was kept"
  printf '%s\n\n%s' "${PLAIN}" "${CAP_NOTE}" >"${REPLY_FILE}"
  turn "copied-cap-${mode}" "${mode}"
  expect "copied-cap-${mode}" "${PLAIN}" "a copied cap line with nothing proposed (${mode}) was kept"
done

# 3. Close to the line but not the line, and the line quoted in a code block: left as written.
NEAR="${PLAIN}"$'\n\n'"Waiting for your approval on the Approvals page."$'\n\n'"(Waiting for your approval on the Approvals page.)"$'\n\n```\n'"${APPROVALS_NOTE}"$'\n```'
for mode in stream stream1 json; do
  printf '%s' "${NEAR}" >"${REPLY_FILE}"
  turn "near-${mode}" "${mode}"
  expect "near-${mode}" "${NEAR}" "a sentence close to the line, or the line in a code block, was changed (${mode})"
done

# 4. A copied line in the middle of a streamed reply: it goes, the text after it stays.
printf 'First part.\n\n%s\n\nSecond part.' "${APPROVALS_NOTE}" >"${REPLY_FILE}"
for mode in stream stream1; do
  printf 'First part.\n\n%s\n\nSecond part.' "${APPROVALS_NOTE}" >"${REPLY_FILE}"
  turn "middle-${mode}" "${mode}"
  expect "middle-${mode}" "First part."$'\n\n'"Second part." "a copied line in the middle of a streamed reply (${mode}) was not taken out cleanly"
done

# 4b. A refusal note ends at its first ".)": the model's text after it stays, whole.
KEEP="I checked the logs."$'\n\n'"(The network proposal wasn't saved: the sandbox can already reach pypi.org.) So you do not need to approve anything; run pip install requests again and it will work (I tested it.)"
for mode in stream stream1 json; do
  printf '%s' "${KEEP}" >"${REPLY_FILE}"
  turn "keep-${mode}" "${mode}"
  expect "keep-${mode}" "${KEEP}" "a paragraph that goes on past a refusal note's first \".)\" lost text (${mode})"
done
# 4c. A copied refusal note with its reason, and a copied note split over two lines: they go.
for mode in stream stream1 json; do
  printf 'Done.\n\n%s' "(The network proposal wasn't saved: the sandbox can already reach pypi.org.)" >"${REPLY_FILE}"
  turn "reason-${mode}" "${mode}"
  expect "reason-${mode}" "Done." "a copied refusal note with its reason (${mode}) was kept"
  printf 'Done.\n\n(Waiting for your approval\non the [Approvals](/mindstone/approvals) page.)' >"${REPLY_FILE}"
  turn "split-${mode}" "${mode}"
  expect "split-${mode}" "Done." "a copied note split over two lines (${mode}) was kept"
done

# 5. Mixed turn: persona capped, skill recorded, the Approvals line copied too. The cap line, then one cue.
for mode in stream stream1 json; do
  { printf '%s\n\n' "${SAID}"; persona_block "mixed-${mode}"; printf '\n\n'; skill_block "mixed-${mode}"; printf '\n\n%s' "${APPROVALS_NOTE}"; } >"${REPLY_FILE}"
  BEFORE="$(kinds skill_install)"
  turn "mixed-${mode}" "${mode}"
  [[ "$(kinds skill_install)" -gt "${BEFORE}" ]] || fail "control: the mixed turn's skill (${mode}) was not recorded"
  expect "mixed-${mode}" "${SAID}"$'\n\n'"${CAP_NOTE}"$'\n\n'"${APPROVALS_NOTE}" "a mixed Console turn (${mode}) is not the cap line then one cue"
done
# 5b. The CLI.
{ printf '%s\n\n' "${SAID}"; persona_block mixed-cli; printf '\n\n'; skill_block mixed-cli; printf '\n\n%s' "${TERMINAL_NOTE}"; } >"${REPLY_FILE}"
./scripts/mindstone chat --once "Propose a persona for me." --session "agent:default:cli-mixed" --json >"${OUT}/cli-mixed.json" 2>"${OUT}/cli-mixed.err" || fail "the CLI turn failed: $(tail -c 400 "${OUT}/cli-mixed.err")"
node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).assistantEntry.text)' "${OUT}/cli-mixed.json" >"${OUT}/cli-mixed.txt"
expect cli-mixed "${SAID}"$'\n\n'"${CAP_NOTE}"$'\n\n'"${TERMINAL_NOTE}" "a mixed CLI turn is not the cap line then one terminal cue"
# 5c. A connector owner turn: stored and sent.
SPOOL="${TEMP_RUNTIME}/mindstone/connectors/loopback"
for _ in $(seq 1 40); do grep -qs '"startedAt"' "${SPOOL}/status.json" && break; sleep 0.25; done
grep -qs '"startedAt"' "${SPOOL}/status.json" || fail "the loopback connector did not start"
{ printf '%s\n\n' "${SAID}"; persona_block mixed-conn; printf '\n\n'; skill_block mixed-conn; printf '\n\n%s' "${CONNECTOR_NOTE}"; } >"${REPLY_FILE}"
printf '{"messageId":"c-mixed","text":"Propose a persona for me.","senderId":"owner","chatId":"dm-owner","chatType":"direct"}\n' >>"${SPOOL}/inbox.jsonl"
for _ in $(seq 1 120); do grep -qs '"inReplyToMessageId":"c-mixed"' "${SPOOL}/outbox.jsonl" && break; sleep 0.25; done
node -e '
const fs = require("fs");
const sent = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).find((m) => m.inReplyToMessageId === "c-mixed");
if (!sent) { console.error("no reply was sent"); process.exit(1); }
process.stdout.write(sent.text);' "${SPOOL}/outbox.jsonl" >"${OUT}/conn-mixed.txt" || fail "the connector turn was not answered"
expect conn-mixed "${SAID}"$'\n\n'"${CAP_NOTE}"$'\n\n'"${CONNECTOR_NOTE}" "a mixed connector turn (sent) is not the cap line then one connector cue"
[[ "$(stored "${CONNECTOR_NOTE}")" == "$(cat "${OUT}/conn-mixed.txt")" ]] || fail "the stored mixed connector reply differs from what was sent: $(stored "${CONNECTOR_NOTE}" | head -c 400)"

# 6. What reaches the model later: transcript recall and a route's messages carry no note.
node --input-type=module -e '
import { DatabaseSync } from "node:sqlite";
import { backfillSqliteMemoryIndex, sqliteMemoryDatabasePath, buildMindStoneRoutePlan } from "./packages/mindstone-core/dist/index.js";
const [said, ...notes] = process.argv.slice(1);
backfillSqliteMemoryIndex({ includeFileMemory: false });
const db = new DatabaseSync(sqliteMemoryDatabasePath());
const chunks = db.prepare("SELECT text FROM memory_chunks WHERE kind = ?").all("transcript").map((row) => row.text);
if (!chunks.some((text) => text.includes(said))) { console.error("control: no recalled transcript chunk carries the stored replies"); process.exit(1); }
// A note quoted in a code block (case 3) is left on purpose; any other copy is a leak.
const leaked = chunks.filter((text) => !text.includes("```")).find((text) => notes.some((note) => text.includes(note)));
if (leaked) { console.error("a recall chunk carries a runtime note: " + leaked.slice(0, 400)); process.exit(1); }
const entry = (role, text) => ({ id: role + text.length, timestamp: "2026-12-05T00:00:00.000Z", sessionKey: "agent:default:plan", agentId: "default", role, text, content: text });
const plan = buildMindStoneRoutePlan({ agentId: "default", sessionKey: "agent:default:plan", model: { provider: "stub", id: "m1" }, entries: [entry("user", "Make a persona."), entry("assistant", said + "\n\n" + notes[2] + "\n\n" + notes[0]), entry("user", "And another?")] });
const assistant = plan.messages.find((m) => m.role === "assistant");
if (!assistant || assistant.text !== said || assistant.content !== said) { console.error("a route message from the transcript carries a runtime note: " + JSON.stringify(assistant).slice(0, 400)); process.exit(1); }
if (!plan.messages.some((m) => m.role === "user" && m.text === "And another?")) { console.error("control: the route lost the user turn"); process.exit(1); }
' "${SAID}" "${APPROVALS_NOTE}" "${TERMINAL_NOTE}" "${CAP_NOTE}" "${CONNECTOR_NOTE}" || fail "the notes reach the model later"

# 7. The stream filter, fuzzed (fixed seed, 1000 replies of notes, near-misses, fences and plain text,
# in parts, some broken off, fed in 1- to 6-character chunks): what is shown is the stored reply.
node --input-type=module -e '
const core = await import("./packages/mindstone-core/dist/index.js");
let seed = 307;
const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
const pick = (list) => list[Math.floor(rnd() * list.length)];
const notes = [core.CONSOLE_APPROVALS_NOTE, core.TERMINAL_APPROVALS_NOTE, core.CONNECTOR_APPROVALS_NOTE, core.PERSONA_CAPPED_NOTE, core.SKILL_CLASH_NOTE, core.extraSkillBlocksNote(2), core.PERSONA_REFUSED_NOTE_START + "bad id (x).)", core.NETWORK_DROPPED_NOTE_START + "already allowed.)"];
const paragraphs = [...notes, "Hello there.", "(a) item\n(b) item", "(The file is big.)", "(Waiting for your approval", "(The persona proposal wasn" + String.fromCharCode(39) + "t saved", "```\ncode " + notes[0] + "\n```", "```js\nx\n```", "~~~\n(T\n~~~", "(", "(Only one persona proposal per reply", notes[0] + " extra", "Text\n" + notes[1], notes[7] + " And more (really.)", "  " + notes[2], notes[3].replace(/ /g, "\n"), notes[0].replace(/ /g, "\n")];
const separators = ["\n\n", "\n", "\r\n\r\n", "\n\n\n", " "];
let bad = 0;
for (let n = 0; n < 1000; n += 1) {
  const parts = [];
  const count = 1 + Math.floor(rnd() * 3);
  for (let p = 0; p < count; p += 1) {
    let text = ""; const k = 1 + Math.floor(rnd() * 4);
    for (let i = 0; i < k; i += 1) text += (i ? pick(separators) : "") + pick(paragraphs);
    parts.push({ text: (rnd() < 0.2 ? "  " : "") + text + (rnd() < 0.3 ? "\n" : ""), failed: rnd() < 0.15 && p < count - 1 });
  }
  const filter = new core.ReplyStreamFilter(); let shown = ""; const size = 1 + Math.floor(rnd() * 6);
  for (const part of parts) { for (let i = 0; i < part.text.length; i += size) shown += filter.push(part.text.slice(i, i + size)); filter.segmentBreak({ failed: part.failed }); }
  const stored = core.stripGatewayNotes(core.extractActionProposals(filter.raw, { repeatedBlocksOnce: true }).text).trim();
  shown += filter.finish(stored);
  if (filter.diverged || shown !== stored) { bad += 1; if (bad === 1) console.error("first: " + JSON.stringify({ parts, size, shown, stored }).slice(0, 600)); }
}
if (bad) { console.error(bad + " of 1000 fuzzed streamed replies showed what was not stored"); process.exit(1); }
// Text after the first closing of a refusal note is shown at once, not held to the end of the paragraph.
{ const filter = new core.ReplyStreamFilter(); const shownNow = filter.push("Done.\n\n" + core.NETWORK_DROPPED_NOTE_START + "x.) more"); if (!shownNow.includes(" more")) { console.error("text after a refusal note was held: " + JSON.stringify(shownNow)); process.exit(1); } }
' || fail "the fuzzed stream filter showed what was not stored"

echo "approval-notes smoke passed"
