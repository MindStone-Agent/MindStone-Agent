#!/usr/bin/env bash
# Tools statement smoke: every Pi-session turn is told exactly which tools it has.
#   - a regular Console user's turn has no tools: the prompt says so, names none, and does not
#     describe a coding agent that runs commands; no tool definitions are sent to the model
#   - an admin's (owner's) turn names exactly the tools it was given, and keeps Pi's own prompt
#   - the statement is built from the session's real tool list
# A stub OpenAI-compatible provider on base+50 records what the model is sent; the gateway is on base+49.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-tools-statement-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 49))"
STUB_PORT="$((SMOKE_PORT_BASE + 50))"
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
echo "== Tools statement smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
fail() { echo "FAIL: $*" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

# The statement on its own.
node --input-type=module <<'JS' || fail "the tools statement"
import { NO_TOOLS_PREAMBLE, TOOLS_STATEMENT_SECTION, createMindStoneToolsStatementExtension, toolsStatement } from "./packages/mindstone-gateway/dist/pi-tools-statement-extension.js";
const bad = [];
const none = toolsStatement([]);
if (!none.includes("You have no tools") || /exactly these/.test(none)) bad.push("no tools: " + none);
const some = toolsStatement(["read", "mcp_docs_search", "read", "bad name", "x".repeat(65)]);
if (!some.includes("exactly these: mcp_docs_search, read.") || some.includes("bad name") || some.includes("xxxx")) bad.push("the list is not the valid names, once each, sorted: " + some);
if (!some.includes("outside server") || toolsStatement(["read"]).includes("outside server")) bad.push("the outside-server line does not follow the mcp_ tools");
const run = (active, options) => { let handler; createMindStoneToolsStatementExtension()({ on: (_event, h) => { handler = h; }, getActiveTools: active }); const event = { type: "before_agent_start", systemPromptOptions: { sections: {}, selectedTools: ["write"], ...options } }; handler(event); return event.systemPromptOptions; };
let out = run(() => []);
if (out.customPrompt !== NO_TOOLS_PREAMBLE || !out.sections[TOOLS_STATEMENT_SECTION].includes("You have no tools")) bad.push("a turn with no tools does not get the plain preamble and the statement");
out = run(() => ["read"]);
if (out.customPrompt !== undefined || !out.sections[TOOLS_STATEMENT_SECTION].includes("exactly these: read.")) bad.push("a turn with tools lost Pi's preamble or names the wrong tools: " + JSON.stringify(out));
out = run(() => [], { customPrompt: "The install's own prompt." });
if (out.customPrompt !== "The install's own prompt.") bad.push("an install's own system prompt was replaced");
out = run(undefined);
if (!out.sections[TOOLS_STATEMENT_SECTION].includes("exactly these: write.")) bad.push("without the session's list, the prompt's own tool list is not used");
out = run(() => { throw new Error("stale"); });
if (!out.sections[TOOLS_STATEMENT_SECTION].includes("exactly these: write.")) bad.push("a failing tool lookup broke the statement");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("statement checks passed");
JS

WORK="${TEMP_RUNTIME}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "builtinTools": ["read"], "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: records the system text and the tool names of each request, and answers in a sentence.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content);
    const messages = Array.isArray(body.messages) ? body.messages : [];
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ system: messages.filter((m) => m.role === "system" || m.role === "developer").map(text).join("\n"), user: messages.filter((m) => m.role === "user").map(text).join("\n"), tools: (body.tools || []).map((t) => t.function && t.function.name) }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "A plain answer." }, null));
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

turn() { # turn ROLE USER CONVERSATION TEXT
  curl -s --max-time 60 -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' -H 'Content-Type: application/json' -H "x-mindstone-user-id: $2" -H "x-mindstone-user-role: $1" -H "x-mindstone-conversation-id: $3" \
    -d '{"model":"mindstone/default","messages":[{"role":"user","content":"'"$4"'"}]}' "${URL}/v1/chat/completions"
}
# sent MARKER CHECKS: the request the stub recorded whose user text holds MARKER, checked by the JS in CHECKS.
sent() { node -e 'const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((r) => r.user.includes(process.argv[2])); const r = rows.at(-1); const bad = []; if (!r) bad.push("the model was never sent that turn"); else new Function("r", "bad", process.argv[3])(r, bad); if (bad.length) { console.error(bad.join("; ") + (r ? "\n--- system text sent ---\n" + r.system.slice(0, 2500) + "\n--- tools: " + JSON.stringify(r.tools) : "")); process.exit(1); }' "${STUB_LOG}" "$1" "$2"; }

[[ "$(turn user smoke-user conv-tools-user 'USER-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "a regular user's turn was not answered"; }
sent USER-TURN-MARK '
if (r.tools.length) bad.push("tool definitions were sent on a turn with no tools: " + r.tools.join(","));
if (!r.system.includes("<available_tools>") || !r.system.includes("You have no tools in this conversation")) bad.push("the prompt does not say the turn has no tools");
if (/exactly these/.test(r.system)) bad.push("the prompt lists tools on a turn with none");
if (/expert coding assistant|executing commands|you may have access to other custom tools/i.test(r.system)) bad.push("the prompt still describes a coding agent with tools");
if (/Do not suggest commands to run or configuration to edit/.test(r.system) === false) bad.push("the prompt does not rule out setup advice");
' || fail "what a regular user's turn tells the model"

[[ "$(turn admin smoke-admin conv-tools-admin 'ADMIN-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an admin's turn was not answered"; }
sent ADMIN-TURN-MARK '
if (!r.tools.includes("read")) bad.push("control: the owner turn was not given the read tool: " + r.tools.join(","));
const line = /The tools you can call in this conversation are exactly these: ([^\n]*)\./.exec(r.system);
if (!line) bad.push("the prompt does not name the turn’s tools");
else if (line[1].split(", ").sort().join(",") !== [...r.tools].sort().join(",")) bad.push("the tools named (" + line[1] + ") are not the tools sent (" + r.tools.join(", ") + ")");
if (r.system.includes("You have no tools")) bad.push("a turn with tools is told it has none");
if (!/expert coding assistant/.test(r.system)) bad.push("the owner turn lost Pi’s own prompt");
' || fail "what an owner's turn tells the model"

echo "PASS: a turn with no tools is told so, in a prompt that no longer describes a coding agent, and is sent no tool definitions; an owner's turn is told exactly the tools it was sent"
