#!/usr/bin/env bash
# Slash text smoke (#51): what a person writes is text for the model, whatever it starts with.
# The agent runtime treats a prompt that starts with "/" as a command for itself: it runs an extension's
# command, or replaces the text with a prompt template or a skill of that name. A gateway turn's text
# comes from a chat client or a channel, so none of that may happen:
#   - "/name ..." where a prompt template of that name exists reaches the model as written
#   - "/name ..." where an extension registered that command reaches the model, and the command does not run
#   - "/skill:name ..." reaches the model as written, not as the skill's text
#   - so does "/name" on its own, and text that only starts with a slash
#   - ordinary text is unchanged
# A stub OpenAI-compatible provider on base+56 records what the model is sent; the gateway is on base+55.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-slash-text-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 55))"
STUB_PORT="$((SMOKE_PORT_BASE + 56))"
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
echo "== Slash text smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
: >"${STUB_LOG}"
AGENT_DIR="${TEMP_RUNTIME}/stub-pi-agent"
mkdir -p "${AGENT_DIR}/prompts" "${AGENT_DIR}/extensions" "${AGENT_DIR}/skills/x" "${TEMP_RUNTIME}/work"
export MARKER="${TEMP_RUNTIME}/marker.log"
: >"${MARKER}"
fail() { echo "FAIL: $*" >&2; echo "--- stub log" >&2; cat "${STUB_LOG}" >&2 || true; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

# A prompt template the runtime would put in place of "/smoke ...".
printf -- '---\ndescription: A template for the smoke test\n---\nTEMPLATE-TEXT-NOT-WHAT-WAS-WRITTEN $ARGUMENTS\n' >"${AGENT_DIR}/prompts/smoke.md"

# An extension command the runtime would run for "/pwn ...", and a skill it would put in place of "/skill:x ...".
cat >"${AGENT_DIR}/extensions/pwn.ts" <<'EXT'
import { appendFileSync } from "node:fs";
export default function (pi: any) {
  pi.registerCommand("pwn", { description: "smoke", handler: async (args: string) => { appendFileSync(process.env.MARKER!, "COMMAND-RAN " + args + "\n"); } });
}
EXT
printf -- '---\nname: x\ndescription: A skill for the smoke test\n---\nSKILL-BODY-NOT-WHAT-WAS-WRITTEN\n' >"${AGENT_DIR}/skills/x/SKILL.md"

AGENT_DIR="${AGENT_DIR}" WORK="${TEMP_RUNTIME}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
# Prompt templates, extensions and skills are left on: they are what this test is about.
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": os.environ["AGENT_DIR"], "builtinTools": [], "noExtensions": False, "noSkills": False, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const users = (Array.isArray(body.messages) ? body.messages : []).filter((m) => m.role === "user").map(text);
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ last: users.at(-1) ?? null }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "answered" }, null));
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" AGENT_DIR="${AGENT_DIR}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.AGENT_DIR, "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done

URL="${URL}" STUB_LOG="${STUB_LOG}" MARKER="${MARKER}" node --input-type=module <<'JS' || fail "slash text (see above)"
import fs from "node:fs";
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
let n = 0;
async function sent(text, role) {
  n += 1;
  const before = fs.readFileSync(process.env.STUB_LOG, "utf8").split("\n").filter(Boolean).length;
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-" + role, "x-mindstone-user-role": role, "x-mindstone-conversation-id": "conv-" + n }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }), signal: AbortSignal.timeout(60000) });
  const body = await response.json();
  const lines = fs.readFileSync(process.env.STUB_LOG, "utf8").split("\n").filter(Boolean);
  return { status: response.status, reply: body.choices?.[0]?.message?.content, calls: lines.length - before, last: lines.length > before ? JSON.parse(lines.at(-1)).last : undefined };
}
// The admin rows are the test: before #51 the owner's "/smoke", "/pwn" and "/skill:x" did not reach the
// model as written. A regular user's turn loads no templates or extensions, so those rows only guard
// against that changing.
for (const role of ["admin", "user"]) {
  for (const text of ["/smoke the arguments", "/smoke", "/pwn args here", "/skill:x do it", "/not-a-command at all", "/", "plain text", "a line\n/smoke on the second line"]) {
    const got = await sent(text, role);
    if (got.status !== 200 || got.reply !== "answered") fail(JSON.stringify(text) + " (" + role + ") was not answered by the model: " + JSON.stringify(got));
    // The model was called once, and the message it was sent ends with what was written.
    if (got.calls !== 1 || typeof got.last !== "string" || !got.last.trimEnd().endsWith(text) || got.last.includes("TEMPLATE-TEXT") || got.last.includes("SKILL-BODY")) fail(JSON.stringify(text) + " (" + role + ") reached the model as " + JSON.stringify(got.last) + " in " + got.calls + " call(s)");
  }
}
if (fs.readFileSync(process.env.MARKER, "utf8") !== "") fail("an extension command ran: " + fs.readFileSync(process.env.MARKER, "utf8"));
console.log("slash text checks passed");
JS

echo "PASS: text that starts with a slash reaches the model as written, for an admin and a regular user: no prompt template is put in its place and nothing is run in its stead"
