#!/usr/bin/env bash
# Approval-claim smoke (#298): a Console reply that says something is waiting for approval when the
# turn recorded no proposal ends with a line saying nothing was sent, streamed or not.
#   - an owner's reply that claims a pending approval with no proposal block gets the correction
#     line, at the end, streamed and not; nothing is recorded; the stored reply carries it too
#   - an owner's reply with a real proposal block gets the Approvals line (#272) and no correction
#   - an owner's reply that mentions approvals without claiming one gets neither line
#   - an owner's reply whose proposal was refused says why (as before) and gets no correction on top
#   - a regular user's turn (no proposal path) gets no correction, whatever the reply says
#   - the claim check itself, over replies that mention approvals legitimately
# A stub OpenAI-compatible provider on base+63 answers Pi with the text in a control file; the
# gateway is on base+62. Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-approval-claim-smoke.XXXXXX")"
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
echo "== Approval-claim smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

URL="http://127.0.0.1:${GATEWAY_PORT}"
OUT="${TEMP_RUNTIME}/out"
REPLY_FILE="${TEMP_RUNTIME}/reply.txt"
mkdir -p "${OUT}" "${TEMP_RUNTIME}/stub-pi-agent"
fail() { echo "FAIL: $*" >&2; echo "--- gateway log tail ---" >&2; tail -n 25 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

APPROVALS_NOTE='(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)'
CORRECTION='(Nothing was sent for approval in this reply. Ask me to propose it again.)'

# The check on its own: replies that claim a pending approval, and replies that mention approvals
# without claiming one (explanations, offers, questions, conditionals, denials). The explanations are
# sentences a real model wrote when asked how approvals work, which an earlier check took for claims.
CORRECTION="${CORRECTION}" node --input-type=module <<'JS' || fail "the claim check"
import { claimsPendingApproval } from "./packages/mindstone-core/dist/index.js";
const claims = [
  "Done. I've drafted the \"Chat check phrase\" skill. It's now waiting for your approval on the Console's Approvals page.",
  "That's the draft, and it's waiting for your approval on the Console's Approvals page, and it won't do anything until you approve it there.",
  "I've put it up for approval; it takes effect only once you switch to it in the Console.",
  "I\u2019ve submitted it for your approval.",
  "I've created the skill and submitted it for your approval.",
  "The persona Wren is pending your approval.",
  "I've put the skill up for approval. You can find it on the Approvals page.",
  "Here it is.\n\nThe skill has been sent for approval on the Approvals page.",
  "I proposed the skill. It's awaiting your approval.",
  "Your new skill is ready and waiting for approval in the Console.",
];
const not = [
  "Skills you ask for go to the Approvals page, where you approve or reject them.",
  "I can propose it for your approval if you'd like.",
  "Would you like me to send it for approval?",
  "Once I propose it, it will be waiting for your approval on the Approvals page.",
  "If you want, I can submit it for approval.",
  "Approval is needed before a skill is installed.",
  "Here is the skill: it replies 'all systems nominal' when you say 'chat check'.",
  "You approved the persona, so it is active once you switch to it.",
  "When a proposal is pending, the Approvals page shows it.",
  "It's queued as a pending item on the Console's Approvals page, and it sits there doing nothing until the owner approves it.",
  "**It's queued for approval, not installed.** It sits on the Console's Approvals page doing nothing until an admin approves it.",
  "**It waits for approval.** It lands as a pending item on the Console's Approvals page and does nothing until someone approves it there.",
  "I haven't sent it for approval yet.",
  "I haven\u2019t sent it for approval yet.",
  "Nothing was sent for your approval.",
  "It is not pending your approval.",
  "- **I can't see the Approvals page.** I know what I sent, not what the Console did with it, so I can't confirm a proposal actually landed.",
  "",
];
const bad = [];
for (const text of claims) if (!claimsPendingApproval(text)) bad.push("missed a claim: " + JSON.stringify(text));
for (const text of not) if (claimsPendingApproval(text)) bad.push("took a mention for a claim: " + JSON.stringify(text));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
JS

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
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

# 1. A claim with no proposal block: the reply ends with the correction, streamed and not, and nothing is recorded.
CLAIM="Done. I've drafted the \"Chat check phrase\" skill. It's now waiting for your approval on the Console's Approvals page."
printf '%s' "${CLAIM}" >"${REPLY_FILE}"
BEFORE="$(proposals)"
for mode in stream json; do
  turn "claim-${mode}" admin "${mode}" "conv-claim-${mode}"
  [[ "$(cat "${OUT}/claim-${mode}.txt")" == "${CLAIM}"$'\n\n'"${CORRECTION}" ]] || fail "an owner's claim with no proposal (${mode}) was not followed by the correction: $(head -c 400 "${OUT}/claim-${mode}.txt")"
done
[[ "$(proposals)" == "${BEFORE}" ]] || fail "control: a reply with no proposal block recorded a proposal"
[[ "$(stored 'Chat check phrase')" == "${CLAIM}"$'\n\n'"${CORRECTION}" ]] || fail "the stored reply does not carry the correction: $(stored 'Chat check phrase' | head -c 300)"

# 2. A real proposal block: the Approvals line, and no correction.
REAL="I've drafted the skill and it is waiting for your approval on the Approvals page.

\`\`\`mindstone-skill-proposal
{\"id\":\"chat-check\",\"label\":\"Chat check\",\"description\":\"Replies all systems nominal\",\"instructions\":\"When the owner says chat check, reply: all systems nominal.\"}
\`\`\`"
printf '%s' "${REAL}" >"${REPLY_FILE}"
for mode in stream json; do
  BEFORE="$(proposals)"
  turn "real-${mode}" admin "${mode}" "conv-real-${mode}"
  [[ "$(proposals)" -gt "${BEFORE}" ]] || fail "control: the real proposal block (${mode}) recorded nothing"
  [[ "$(cat "${OUT}/real-${mode}.txt")" == "I've drafted the skill and it is waiting for your approval on the Approvals page."$'\n\n'"${APPROVALS_NOTE}" ]] || fail "a recorded proposal (${mode}) did not end with the Approvals line alone: $(head -c 400 "${OUT}/real-${mode}.txt")"
done

# 3. A mention of approvals that claims nothing: neither line.
MENTION="Skills you ask for go to the Approvals page, where you approve or reject them. I can propose one if you'd like."
printf '%s' "${MENTION}" >"${REPLY_FILE}"
for mode in stream json; do
  turn "mention-${mode}" admin "${mode}" "conv-mention-${mode}"
  [[ "$(cat "${OUT}/mention-${mode}.txt")" == "${MENTION}" ]] || fail "a reply that only mentions approvals (${mode}) was changed: $(head -c 400 "${OUT}/mention-${mode}.txt")"
done

# 4. A proposal block that is refused: the reply says why (as before), and no correction is added on top.
REFUSED="It's waiting for your approval.

\`\`\`mindstone-skill-proposal
{\"id\":\"Not A Valid Id\",\"label\":\"x\"}
\`\`\`"
printf '%s' "${REFUSED}" >"${REPLY_FILE}"
turn refused admin json conv-refused
grep -q "The skill proposal wasn't saved" "${OUT}/refused.txt" || fail "control: the refused block was not said as refused: $(head -c 400 "${OUT}/refused.txt")"
if grep -qF "Nothing was sent for approval" "${OUT}/refused.txt"; then fail "a refused proposal got the correction on top of the refusal"; fi

# 5. A regular user's turn has no proposal path: no correction, whatever the reply says.
printf '%s' "${CLAIM}" >"${REPLY_FILE}"
for mode in stream json; do
  turn "user-${mode}" user "${mode}" "conv-user-${mode}"
  [[ "$(cat "${OUT}/user-${mode}.txt")" == "${CLAIM}" ]] || fail "a regular user's reply (${mode}) was changed: $(head -c 400 "${OUT}/user-${mode}.txt")"
done

# 6. A later turn in a conversation whose proposal is still pending may say so: no correction.
turn followup admin json conv-real-json
[[ "$(cat "${OUT}/followup.txt")" == "${CLAIM}" ]] || fail "a claim in a conversation with a proposal still pending was corrected: $(head -c 400 "${OUT}/followup.txt")"

echo "approval-claim smoke passed"
