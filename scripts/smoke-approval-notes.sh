#!/usr/bin/env bash
# Approval-notes smoke (#307, after #272 and #298): the notes at the end of an owner's reply (where
# to approve, why a proposal wasn't saved) are the runtime's, said from the turn's state. A copy the
# model wrote itself, read from earlier replies that ended with one, is taken out first.
#   - the persona cap is full: a reply with a persona block and a copied Approvals line ends with
#     the cap line and no Approvals line, streamed and not
#   - a copied Approvals line, or a copied cap line, with nothing proposed: no note at all
#   - a sentence close to the line but not the line, and the line quoted in a code block, stay
#   - a copied line in the middle of a streamed reply goes, and the text after it stays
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
c["channels"] = {"loopback": {"enabled": True, "allowedSenders": ["clint"], "ownerSenders": ["clint"], "pollMs": 100}}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: streams whatever the control file holds, a few characters at a time.
STUB_PORT="${STUB_PORT}" REPLY_FILE="${REPLY_FILE}" node -e '
const fs = require("fs");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
require("http").createServer((req, res) => {
  req.on("data", () => {});
  req.on("end", async () => {
    const text = fs.readFileSync(process.env.REPLY_FILE, "utf8");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "" }, null));
    for (let i = 0; i < text.length; i += 7) { res.write(chunk({ content: text.slice(i, i + 7) }, null)); await sleep(2); }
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

# turn NAME STREAM: one Console (chat completions) owner turn; the reply text goes to ${OUT}/NAME.txt.
turn() {
  URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const [file, stream, conversation] = process.argv.slice(1);
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", stream: stream === "stream", messages: [{ role: "user", content: "Propose a persona for me." }] }), signal: AbortSignal.timeout(60000) });
if (response.status !== 200) { console.error("status " + response.status + ": " + (await response.text()).slice(0, 300)); process.exit(1); }
let text = "";
if (stream === "stream") {
  for (const block of (await response.text()).split("\n\n")) { const data = block.replace(/^data: /, ""); if (!data || data === "[DONE]") continue; text += JSON.parse(data).choices[0].delta.content ?? ""; }
} else text = (await response.json()).choices[0].message.content;
fs.writeFileSync(file, text);' "${OUT}/$1.txt" "$2" "conv-$1" || fail "turn $1 was not answered"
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
for mode in stream json; do
  { printf '%s\n\n' "${SAID}"; persona_block "capped-${mode}"; printf '\n\n%s' "${APPROVALS_NOTE}"; } >"${REPLY_FILE}"
  turn "capped-${mode}" "${mode}"
  [[ "$(kinds persona_create)" == "3" ]] || fail "control: the capped persona (${mode}) was recorded"
  expect "capped-${mode}" "${SAID}"$'\n\n'"${CAP_NOTE}" "a capped persona turn with a copied Approvals line (${mode}) is not the cap line alone"
  [[ "$(stored "${CAP_NOTE}")" == "${SAID}"$'\n\n'"${CAP_NOTE}" ]] || fail "the stored capped reply (${mode}) is not the cap line alone: $(stored "${CAP_NOTE}" | head -c 400)"
done

# 2. Nothing proposed: a copied Approvals line, or a copied cap line, is taken out.
for mode in stream json; do
  printf '%s\n\n%s' "${PLAIN}" "${APPROVALS_NOTE}" >"${REPLY_FILE}"
  turn "copied-${mode}" "${mode}"
  expect "copied-${mode}" "${PLAIN}" "a copied Approvals line with nothing proposed (${mode}) was kept"
  printf '%s\n\n%s' "${PLAIN}" "${CAP_NOTE}" >"${REPLY_FILE}"
  turn "copied-cap-${mode}" "${mode}"
  expect "copied-cap-${mode}" "${PLAIN}" "a copied cap line with nothing proposed (${mode}) was kept"
done

# 3. Close to the line but not the line, and the line quoted in a code block: left as written.
NEAR="${PLAIN}"$'\n\n'"Waiting for your approval on the Approvals page."$'\n\n'"(Waiting for your approval on the Approvals page.)"$'\n\n```\n'"${APPROVALS_NOTE}"$'\n```'
for mode in stream json; do
  printf '%s' "${NEAR}" >"${REPLY_FILE}"
  turn "near-${mode}" "${mode}"
  expect "near-${mode}" "${NEAR}" "a sentence close to the line, or the line in a code block, was changed (${mode})"
done

# 4. A copied line in the middle of a streamed reply: it goes, the text after it stays.
printf 'First part.\n\n%s\n\nSecond part.' "${APPROVALS_NOTE}" >"${REPLY_FILE}"
turn middle stream
expect middle "First part."$'\n\n'"Second part." "a copied line in the middle of a streamed reply was not taken out cleanly"

# 5. Mixed turn: persona capped, skill recorded, the Approvals line copied too. The cap line, then one cue.
for mode in stream json; do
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
printf '{"messageId":"c-mixed","text":"Propose a persona for me.","senderId":"clint","chatId":"dm-clint","chatType":"direct"}\n' >>"${SPOOL}/inbox.jsonl"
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

echo "approval-notes smoke passed"
