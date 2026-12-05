#!/usr/bin/env bash
# Approval-cue smoke (#298, after #272): when a turn records a proposal, the gateway or CLI ends the
# owner's reply with where to decide it, one line, whatever the model wrote.
#   - the Console (chat completions): the Approvals line with its link, and only that line, streamed
#     and not; a turn with no proposal gets no line
#   - a CLI chat turn (`mindstone chat --once`) and a gateway webchat turn (/chat/send) with a
#     proposal end with the terminal line; with no proposal, nothing is added
#   - a connector owner turn (loopback) ends with the connector line, in the stored reply and in
#     what was sent; with no proposal, nothing; a non-owner connector turn whose memory proposal is
#     recorded gets no line; a reply that is only a proposal block posts the line alone
#   - RPC chat.send gets the terminal line; a turn whose only proposal was refused gets none
#   - a connector whose sends wait for approval (approval_required) adds no line: a proposal-only
#     reply makes its proposal card and no send card, and a held draft is the reply alone
# A stub OpenAI-compatible provider on base+63 answers Pi with the text in a control file; the
# gateway is on base+62. Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-approval-cue-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 62))"
STUB_PORT="$((SMOKE_PORT_BASE + 63))"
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
echo "== Approval-cue smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

URL="http://127.0.0.1:${GATEWAY_PORT}"
OUT="${TEMP_RUNTIME}/out"
REPLY_FILE="${TEMP_RUNTIME}/reply.txt"
mkdir -p "${OUT}" "${TEMP_RUNTIME}/stub-pi-agent"
fail() { echo "FAIL: $*" >&2; echo "--- gateway log tail ---" >&2; tail -n 25 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

APPROVALS_NOTE='(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)'

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["channels"] = {"loopback": {"enabled": True, "allowedSenders": ["owner", "alice"], "ownerSenders": ["owner"], "pollMs": 100}}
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

proposals() { { grep -rho '"approval_proposed"' "${TEMP_RUNTIME}/mindstone" 2>/dev/null || true; } | wc -l | tr -d ' '; }

# turn NAME ROLE STREAM CONVERSATION: one chat-completions turn; the reply text goes to ${OUT}/NAME.txt.
turn() {
  URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const [file, role, stream, conversation] = process.argv.slice(1);
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-" + role, "x-mindstone-user-role": role, "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", stream: stream === "stream", messages: [{ role: "user", content: "Create a skill and propose it for my approval." }] }), signal: AbortSignal.timeout(60000) });
if (response.status !== 200) { console.error("status " + response.status + ": " + (await response.text()).slice(0, 300)); process.exit(1); }
let text = "";
if (stream === "stream") {
  for (const block of (await response.text()).split("\n\n")) { const data = block.replace(/^data: /, ""); if (!data || data === "[DONE]") continue; text += JSON.parse(data).choices[0].delta.content ?? ""; }
} else text = (await response.json()).choices[0].message.content;
fs.writeFileSync(file, text);' "${OUT}/$1.txt" "$2" "$3" "$4" || fail "turn $1 was not answered"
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

SAID="I've drafted the chat-check skill."
skill_reply() {
  printf '%s\n\n```mindstone-skill-proposal\n{"id":"%s","label":"Chat check","description":"Replies all systems nominal","instructions":"When the owner says chat check, reply: all systems nominal."}\n```' "${SAID}" "$1" >"${REPLY_FILE}"
}
PLAIN="Chat check is a phrase you can say to see that I answer."

# 1. The Console: a recorded proposal ends with the Approvals line alone, streamed and not.
for mode in stream json; do
  skill_reply "console-${mode}"
  BEFORE="$(proposals)"
  turn "console-${mode}" admin "${mode}" "conv-console-${mode}"
  [[ "$(proposals)" -gt "${BEFORE}" ]] || fail "control: the Console proposal block (${mode}) recorded nothing"
  [[ "$(cat "${OUT}/console-${mode}.txt")" == "${SAID}"$'\n\n'"${APPROVALS_NOTE}" ]] || fail "a Console turn with a proposal (${mode}) did not end with the Approvals line alone: $(head -c 400 "${OUT}/console-${mode}.txt")"
done
# 2. The Console with no proposal: nothing added.
printf '%s' "${PLAIN}" >"${REPLY_FILE}"
turn console-plain admin json conv-console-plain
[[ "$(cat "${OUT}/console-plain.txt")" == "${PLAIN}" ]] || fail "a Console turn with no proposal was changed: $(head -c 400 "${OUT}/console-plain.txt")"

# 3. The owner's other surfaces: one plain line, no link.
TERMINAL_NOTE='(Waiting for your approval: run `mindstone approvals list`, or open Approvals in the MindStone Console.)'
CONNECTOR_NOTE='(Waiting for your approval: open Approvals in the MindStone Console.)'
# 3a. CLI chat: the terminal line after a proposal; nothing after a plain reply.
cli_turn() { ./scripts/mindstone chat --once "$2" --session "agent:default:cli-$1" --json >"${OUT}/cli-$1.json" 2>"${OUT}/cli-$1.err" || fail "the CLI turn $1 failed: $(tail -c 400 "${OUT}/cli-$1.err")"; node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).assistantEntry.text)' "${OUT}/cli-$1.json" >"${OUT}/cli-$1.txt"; }
skill_reply cli-skill
BEFORE="$(proposals)"
cli_turn skill "Create a chat check skill."
[[ "$(proposals)" -gt "${BEFORE}" ]] || fail "control: the CLI turn's proposal block recorded nothing"
[[ "$(cat "${OUT}/cli-skill.txt")" == "${SAID}"$'\n\n'"${TERMINAL_NOTE}" ]] || fail "a CLI turn with a proposal did not end with the terminal line alone: $(head -c 400 "${OUT}/cli-skill.txt")"
printf '%s' "${PLAIN}" >"${REPLY_FILE}"
cli_turn plain "What is chat check?"
[[ "$(cat "${OUT}/cli-plain.txt")" == "${PLAIN}" ]] || fail "a CLI turn with no proposal was changed: $(head -c 400 "${OUT}/cli-plain.txt")"

# 3b. The gateway's webchat (/chat/send) is the owner's terminal surface too.
skill_reply rest-skill
URL="${URL}" node --input-type=module -e '
const response = await fetch(process.env.URL + "/chat/send", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ text: "Create a chat check skill.", sessionKey: "agent:default:rest-skill" }), signal: AbortSignal.timeout(60000) });
if (response.status !== 200) { console.error("status " + response.status); process.exit(1); }
process.stdout.write((await response.json()).entry.text);' >"${OUT}/rest-skill.txt" || fail "the webchat turn was not answered"
[[ "$(cat "${OUT}/rest-skill.txt")" == "${SAID}"$'\n\n'"${TERMINAL_NOTE}" ]] || fail "a webchat turn with a proposal did not end with the terminal line alone: $(head -c 400 "${OUT}/rest-skill.txt")"

# 3c. Connectors (loopback): the owner's DM gets the connector line; a plain reply and a non-owner's
# recorded memory proposal get none. What was sent is what was stored.
SPOOL="${TEMP_RUNTIME}/mindstone/connectors/loopback"
for _ in $(seq 1 40); do grep -qs '"startedAt"' "${SPOOL}/status.json" && break; sleep 0.25; done
grep -qs '"startedAt"' "${SPOOL}/status.json" || fail "the loopback connector did not start"
# connector_turn ID SENDER: one DM; the sent reply goes to ${OUT}/conn-ID.txt.
connector_turn() {
  printf '{"messageId":"%s","text":"Create a chat check skill.","senderId":"%s","chatId":"dm-%s","chatType":"direct"}\n' "$1" "$2" "$2" >>"${SPOOL}/inbox.jsonl"
  for _ in $(seq 1 120); do grep -qs "\"inReplyToMessageId\":\"$1\"" "${SPOOL}/outbox.jsonl" && break; sleep 0.25; done
  ID="$1" node -e '
const fs = require("fs");
const lines = fs.existsSync(process.argv[1]) ? fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
const sent = lines.find((m) => m.inReplyToMessageId === process.env.ID);
if (!sent) { console.error("no reply was sent for " + process.env.ID); process.exit(1); }
process.stdout.write(sent.text);' "${SPOOL}/outbox.jsonl" >"${OUT}/conn-$1.txt" || fail "the connector turn $1 was not answered"
}
skill_reply conn-skill
BEFORE="$(proposals)"
connector_turn c-skill owner
[[ "$(proposals)" -gt "${BEFORE}" ]] || fail "control: the connector owner turn's proposal block recorded nothing"
[[ "$(stored "${CONNECTOR_NOTE}")" == "${SAID}"$'\n\n'"${CONNECTOR_NOTE}" ]] || fail "a connector owner turn with a proposal did not end with the connector line alone: $(stored "${CONNECTOR_NOTE}" | head -c 400)"
[[ "$(cat "${OUT}/conn-c-skill.txt")" == "$(stored "${CONNECTOR_NOTE}")" ]] || fail "what was sent differs from the stored connector reply: $(head -c 400 "${OUT}/conn-c-skill.txt")"
printf '%s' "${PLAIN}" >"${REPLY_FILE}"
connector_turn c-plain owner
[[ "$(cat "${OUT}/conn-c-plain.txt")" == "${PLAIN}" ]] || fail "a connector owner turn with no proposal was changed: $(head -c 400 "${OUT}/conn-c-plain.txt")"
printf '%s\n\n```mindstone-memory-proposal\n{"path":"notes/chat-check.md","content":"Chat check means reply all systems nominal."}\n```' "${SAID}" >"${REPLY_FILE}"
BEFORE="$(proposals)"
connector_turn c-guest alice
[[ "$(proposals)" -gt "${BEFORE}" ]] || fail "control: the non-owner's memory proposal recorded nothing, so this case proves nothing"
[[ "$(cat "${OUT}/conn-c-guest.txt")" == "${SAID}" ]] || fail "a non-owner connector turn got an approvals line: $(head -c 400 "${OUT}/conn-c-guest.txt")"

# 3d. The gateway's RPC chat.send is the same terminal surface.
skill_reply rpc-skill
URL="${URL}" node --input-type=module -e '
const response = await fetch(process.env.URL + "/rpc", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: "1", method: "chat.send", params: { message: "Create a chat check skill.", sessionKey: "agent:default:rpc-skill" } }), signal: AbortSignal.timeout(60000) });
const body = await response.json();
if (response.status !== 200 || !body.ok) { console.error("status " + response.status + " " + JSON.stringify(body).slice(0, 300)); process.exit(1); }
process.stdout.write(body.result.entry.text);' >"${OUT}/rpc-skill.txt" || fail "the RPC chat.send turn was not answered"
[[ "$(cat "${OUT}/rpc-skill.txt")" == "${SAID}"$'\n\n'"${TERMINAL_NOTE}" ]] || fail "an RPC chat.send turn with a proposal did not end with the terminal line alone: $(head -c 400 "${OUT}/rpc-skill.txt")"

# 3e. A turn whose only proposal was refused says why and gets no line.
printf '%s\n\n```mindstone-skill-proposal\n{"id":"Not A Valid Id","label":"x"}\n```' "${SAID}" >"${REPLY_FILE}"
BEFORE="$(proposals)"
cli_turn refused "Create a chat check skill."
[[ "$(proposals)" == "${BEFORE}" ]] || fail "control: the refused skill block was recorded"
grep -qF "The skill proposal wasn't saved" "${OUT}/cli-refused.txt" || fail "control: the refused block was not said as refused: $(head -c 400 "${OUT}/cli-refused.txt")"
if grep -qF "Waiting for your approval" "${OUT}/cli-refused.txt"; then fail "a turn whose only proposal was refused got an approvals line: $(head -c 400 "${OUT}/cli-refused.txt")"; fi

# 3f. A connector owner reply that is only a proposal block posts the connector line alone.
printf '```mindstone-skill-proposal\n{"id":"conn-only","label":"Chat check","description":"Replies all systems nominal","instructions":"When the owner says chat check, reply: all systems nominal."}\n```' >"${REPLY_FILE}"
connector_turn c-only owner
[[ "$(cat "${OUT}/conn-c-only.txt")" == "${CONNECTOR_NOTE}" ]] || fail "a connector owner reply that was only a proposal block did not post the connector line alone: $(head -c 400 "${OUT}/conn-c-only.txt")"

# 3g. A connector whose sends wait for approval (sendPolicy approval_required, email's default):
# no line. A reply that is only a proposal block makes its proposal card and no send card; a reply
# with text is held as a draft without the line.
kinds() { node -e '
const fs = require("fs"); const p = process.argv[1];
const actions = fs.existsSync(p) ? JSON.parse(fs.readFileSync(p, "utf8")).actions : [];
process.stdout.write(String(actions.filter((a) => a.kind === process.argv[2]).length));' "${TEMP_RUNTIME}/mindstone/approvals/actions.json" "$1"; }
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["channels"]["loopback"]["sendPolicy"] = "approval_required"
p.write_text(json.dumps(c, indent=2) + "\n")
PY
RESTART_MARK="${TEMP_RUNTIME}/restart.mark"; touch "${RESTART_MARK}"; sleep 1
./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do [[ "${SPOOL}/status.json" -nt "${RESTART_MARK}" ]] && grep -qs '"startedAt"' "${SPOOL}/status.json" && break; sleep 0.25; done
[[ "${SPOOL}/status.json" -nt "${RESTART_MARK}" ]] || fail "the loopback connector did not restart"
# held_turn ID: one owner DM; waits until the turn has recorded its skill card.
held_turn() {
  local before; before="$(kinds skill_install)"
  printf '{"messageId":"%s","text":"Create a chat check skill.","senderId":"owner","chatId":"dm-owner","chatType":"direct"}\n' "$1" >>"${SPOOL}/inbox.jsonl"
  for _ in $(seq 1 120); do [[ "$(kinds skill_install)" -gt "${before}" ]] && break; sleep 0.25; done
  [[ "$(kinds skill_install)" -gt "${before}" ]] || fail "control: the held connector turn $1 recorded no skill card"
  sleep 2
}
printf '```mindstone-skill-proposal\n{"id":"held-only","label":"Chat check","description":"Replies all systems nominal","instructions":"When the owner says chat check, reply: all systems nominal."}\n```' >"${REPLY_FILE}"
SENDS="$(kinds connector_send)"
held_turn h-only
[[ "$(kinds connector_send)" == "${SENDS}" ]] || fail "a proposal-only reply on an approval_required connector made a send card: $(node -e 'const a = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).actions.filter((x) => x.kind === "connector_send").at(-1); process.stdout.write(JSON.stringify(a?.send ?? {}).slice(0, 300))' "${TEMP_RUNTIME}/mindstone/approvals/actions.json")"
if grep -qs '"inReplyToMessageId":"h-only"' "${SPOOL}/outbox.jsonl"; then fail "a proposal-only reply on an approval_required connector was sent"; fi
skill_reply held-text
held_turn h-text
[[ "$(kinds connector_send)" == "$((SENDS + 1))" ]] || fail "control: the reply with text on an approval_required connector was not held as one draft"
HELD="$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).actions.filter((x) => x.kind === "connector_send").at(-1).send.text)' "${TEMP_RUNTIME}/mindstone/approvals/actions.json")"
[[ "${HELD}" == "${SAID}" ]] || fail "a draft held on an approval_required connector carries more than the reply: ${HELD:0:300}"

echo "approval-cue smoke passed"
