#!/usr/bin/env bash
# A turn that ended on a failed model call is not answered as a finished turn, on either answer path (#551).
# A stub provider writes text, calls the read tool, and answers 500 to the call after the tool result.
#   - streamed: the text shown stays and a line says the reply stopped (as since #147)
#   - without stream: 200 with finish_reason "error" and mindstone.cutOff, never finish_reason "stop"
#   - /v1/responses without stream: status "incomplete" and the same mindstone.cutOff
#   - the same signal both ways: one turn is never stopped for the stream and finished for the JSON answer
#   - control: a turn whose model call finished is finish_reason "stop" with no mindstone.cutOff, both ways
#   - control: a turn whose earlier model call failed and whose last one finished is a finished turn too
#   - a streamed turn stopped from another surface before it wrote anything still ends with the stopped line
#   - /agents/<id>/runs: a cut-off turn carries cutOff: true beside an assistant entry; a turn whose model
#     never answered is ok: false with code "model_call_failed" and no cutOff
# Synthetic text only. The gateway is on base+130, the stub on base+131.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-chat-cut-off-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 130))"
STUB_PORT="$((SMOKE_PORT_BASE + 131))"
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
echo "== Chat completions cut-off smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

URL="http://127.0.0.1:${GATEWAY_PORT}"
OUT="${TEMP_RUNTIME}/out"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
STUB_FLAGS="${TEMP_RUNTIME}/stub-flags"
WORK="${TEMP_RUNTIME}/work"
mkdir -p "${OUT}" "${STUB_FLAGS}" "${TEMP_RUNTIME}/stub-pi-agent" "${WORK}"
echo "the note says hello" >"${WORK}/note.txt"
fail() { echo "FAIL: $*" >&2; echo "--- gateway log tail ---" >&2; tail -n 25 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

WORK="${WORK}" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["gateway"]["http"].setdefault("responses", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "gatewayBuiltinTools": ["read"], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider. With no tool result in the request it writes a line and calls the read tool. With one,
# it is the turn's last model call: it answers 500, or (flag "plain") a finished answer. With flag
# "failOnce" the call after the tool answers the 500 once and its retry (a call of its own) answers, so an
# earlier model call of the turn failed and the last one finished. With flag "hold" its first call never
# answers, so the turn can be stopped from another surface before it wrote anything. With flag "failFirst"
# its first call answers 500, so the turn fails before it wrote anything.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_FLAGS="${STUB_FLAGS}" WORK="${WORK}" node -e '
const fs = require("fs");
const flag = (name) => fs.existsSync(process.env.STUB_FLAGS + "/" + name);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const FIRST = "Let me read the note first.";
const ANSWER = "The note says hello.";
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", async () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const afterTool = messages.some((m) => m.role === "tool");
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ afterTool, tools: messages.filter((m) => m.role === "tool").length }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    const say = async (text, size, ms) => { for (let i = 0; i < text.length; i += size) { res.write(chunk({ content: text.slice(i, i + size) }, null)); await sleep(ms); } };
    // The first model call of the turn, with "hold": it never answers, so the turn is stopped from another
    // surface before it wrote anything.
    if (!afterTool && flag("hold")) return;
    // The first model call of the turn fails, before the turn wrote anything at all: a failed turn, not a cut-off one.
    if (!afterTool && flag("failFirst")) { res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-DOWN" } })); return; }
    // The last model call of the turn, after the tool ran: the provider is down (for one attempt, with "failOnce").
    if (afterTool && flag("failOnce") && !flag("failed-once")) { fs.writeFileSync(process.env.STUB_FLAGS + "/failed-once", "1"); res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-DOWN" } })); return; }
    if (afterTool && !flag("plain") && !flag("failOnce")) { res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-DOWN" } })); return; }
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "" }, null));
    if (flag("plain") || (afterTool && flag("failOnce"))) { await say(ANSWER, 6, 10); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    await say(FIRST + "\n", 5, 10);
    res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: process.env.WORK + "/note.txt" }) } }] }, null));
    res.write(chunk({}, "tool_calls"));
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

# stream NAME CONVERSATION TEXT: a streamed turn, its reply text and finish reason kept in ${OUT}/NAME.json.
stream() {
  URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const [name, conversation, text] = process.argv.slice(1);
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages: [{ role: "user", content: text }] }), signal: AbortSignal.timeout(120000) });
const chunks = []; let buffer = "", done = false, finish = null; const decoder = new TextDecoder();
for await (const part of response.body) {
  buffer += decoder.decode(part, { stream: true });
  let at;
  while ((at = buffer.indexOf("\n\n")) >= 0) {
    const data = buffer.slice(0, at).replace(/^data: /, ""); buffer = buffer.slice(at + 2);
    if (data === "[DONE]") { done = true; continue; }
    const parsed = JSON.parse(data); const choice = parsed.choices[0];
    if (choice.finish_reason) finish = choice.finish_reason;
    if (choice.delta.content) chunks.push(choice.delta.content);
  }
}
fs.writeFileSync(name, JSON.stringify({ status: response.status, type: response.headers.get("content-type"), text: chunks.join(""), done, finish }));' "${OUT}/$1.json" "$2" "$3"
}
# plain NAME CONVERSATION TEXT [PATH]: a turn without stream, on chat completions or /v1/responses.
plain() {
  local code
  code="$(curl -s --max-time 120 -o "${OUT}/$1.json" -w '%{http_code}' -X POST \
    -H 'content-type: application/json' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-user-role: admin' \
    -H "x-mindstone-conversation-id: $2" \
    -d "$(URL="${URL}" node -e 'process.stdout.write(JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: process.argv[1] }], input: process.argv[1] }))' "$3")" \
    "${URL}${4:-/v1/chat/completions}")"
  printf '%s' "${code}" >"${OUT}/$1.status"
  printf '%s' "${code}"
}
check() { node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const bad = []; new Function("r", "bad", process.argv[2])(r, bad); if (bad.length) { console.error(bad.join("; ") + "\n" + JSON.stringify(r).slice(0, 1200)); process.exit(1); }' "${OUT}/$1.json" "$2"; }
status_of() { cat "${OUT}/$1.status"; }
# runs NAME TEXT: an App Engine run on /agents/<id>/runs, the answer kept in ${OUT}/NAME.json. The run gets a
# session of its own: the default one is shared with the turns above, and a turn that starts on the leftover
# tool call of one of them is not a first call.
runs() {
  local code
  code="$(curl -s --max-time 120 -o "${OUT}/$1.json" -w '%{http_code}' -X POST \
    -H 'content-type: application/json' \
    --data-binary "$(URL="${URL}" node -e 'process.stdout.write(JSON.stringify({ input: process.argv[2], sessionKey: "agent:default:" + process.argv[1] }))' "$1" "$2")" \
    "${URL}/agents/default/runs")"
  printf '%s' "${code}" >"${OUT}/$1.status"
  printf '%s' "${code}"
}

# 1. The turn's last model call fails after text was written. Streamed, the client sees the text and a line saying it stopped (#147, as before).
stream cut-stream conv-cut-stream "What does the note say?"
check cut-stream '
if (r.status !== 200 || !/text\/event-stream/.test(r.type)) bad.push("not a 200 event stream");
if (r.text !== "Let me read the note first.\n\n[The reply stopped here: the turn failed before it was finished.]") bad.push("the stream is " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "the streamed turn whose last model call failed"

# 2. The same turn without stream: not a finished answer. The text is what the turn wrote, and the answer says it was cut off.
[[ "$(plain cut-json conv-cut-json "What does the note say?")" == "200" ]] || fail "a cut-off turn without stream was answered $(status_of cut-json), not 200 with the cut-off signal: $(head -c 300 "${OUT}/cut-json.json")"
check cut-json '
if (r.choices?.[0]?.finish_reason !== "error") bad.push("finish_reason is " + JSON.stringify(r.choices?.[0]?.finish_reason) + ", so the answer says the turn finished");
if (r.mindstone?.cutOff?.reason !== "model_call_failed") bad.push("the answer does not say the turn was cut off: " + JSON.stringify(r.mindstone?.cutOff));
if (r.choices?.[0]?.message?.content !== "Let me read the note first.") bad.push("the content is " + JSON.stringify(r.choices?.[0]?.message?.content));
if (String(r.choices?.[0]?.message?.content ?? "").includes("The reply stopped here")) bad.push("the streamed reply\u0027s line is in the content");
' || fail "the turn whose last model call failed, without stream: the answer reads as a finished turn (#551)"
grep -q '"afterTool":true' "${STUB_LOG}" || fail "the stub never saw the tool result: the tool call did not run"

# 3. The two paths agree about that turn: stopped one way, cut off the other, never finished by either.
node -e '
const fs = require("fs");
const streamed = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const plain = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const stopped = /^\[The reply stopped here/.test(streamed.text.split("\n\n").at(-1) ?? "");
const cutOff = plain.choices?.[0]?.finish_reason !== "stop" && plain.mindstone?.cutOff;
if (!stopped) { console.error("the streamed answer did not say the reply stopped"); process.exit(1); }
if (!cutOff) { console.error("the answer without stream said the turn finished"); process.exit(1); }
' "${OUT}/cut-stream.json" "${OUT}/cut-json.json" || fail "the streamed and the JSON answer disagree about the same turn"

# 4. /v1/responses without stream says it the same way.
[[ "$(plain cut-responses conv-cut-responses "What does the note say?" /v1/responses)" == "200" ]] || fail "/v1/responses: a cut-off turn was answered $(status_of cut-responses): $(head -c 300 "${OUT}/cut-responses.json")"
check cut-responses '
if (r.status !== "incomplete") bad.push("status is " + JSON.stringify(r.status) + ", so the response says the turn finished");
if (r.incomplete_details?.reason !== "error") bad.push("the response does not say why it is incomplete: " + JSON.stringify(r.incomplete_details));
if (r.mindstone?.cutOff?.reason !== "model_call_failed") bad.push("the response does not say the turn was cut off: " + JSON.stringify(r.mindstone?.cutOff));
if (r.output_text !== "Let me read the note first.") bad.push("output_text is " + JSON.stringify(r.output_text));
' || fail "/v1/responses: a turn whose last model call failed reads as a finished response (#551)"

# 5. Control: a turn whose model call finished is finish_reason "stop", with no cut-off signal, both ways.
touch "${STUB_FLAGS}/plain"
[[ "$(plain ok-json conv-ok-json "Say something plain.")" == "200" ]] || fail "a finished turn was not answered 200: $(head -c 300 "${OUT}/ok-json.json")"
check ok-json '
if (r.choices?.[0]?.finish_reason !== "stop") bad.push("finish_reason is " + JSON.stringify(r.choices?.[0]?.finish_reason));
if (r.mindstone?.cutOff !== undefined) bad.push("a finished turn says it was cut off: " + JSON.stringify(r.mindstone?.cutOff));
if (r.choices?.[0]?.message?.content !== "The note says hello.") bad.push("the content is " + JSON.stringify(r.choices?.[0]?.message?.content));
' || fail "a finished turn without stream is no longer finish_reason stop"
stream ok-stream conv-ok-stream "Say something plain."
check ok-stream '
if (r.text !== "The note says hello.") bad.push("the stream is " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a finished streamed turn is no longer a plain reply with finish_reason stop"
[[ "$(plain ok-responses conv-ok-responses "Say something plain." /v1/responses)" == "200" ]] || fail "/v1/responses: a finished turn was not answered 200"
check ok-responses '
if (r.status !== "completed") bad.push("status is " + JSON.stringify(r.status));
if (r.incomplete_details !== undefined) bad.push("a finished response says it is incomplete: " + JSON.stringify(r.incomplete_details));
if (r.mindstone?.cutOff !== undefined) bad.push("a finished response says it was cut off: " + JSON.stringify(r.mindstone?.cutOff));
' || fail "/v1/responses: a finished turn is no longer a completed response"
rm "${STUB_FLAGS}/plain"

# 6. Control: one model call of the turn failed and the last one finished. That turn is a finished turn: its
# answer is not cut off (only the *last* call decides), and the failure of an earlier one doesn't leak in.
touch "${STUB_FLAGS}/failOnce"
after_tool_before="$(grep -c '"afterTool":true' "${STUB_LOG}" || true)"
[[ "$(plain ok-retry-json conv-ok-retry-json "What does the note say?")" == "200" ]] || fail "a turn whose earlier model call failed was answered $(status_of ok-retry-json): $(head -c 300 "${OUT}/ok-retry-json.json")"
rm "${STUB_FLAGS}/failOnce"
check ok-retry-json '
if (r.choices?.[0]?.finish_reason !== "stop") bad.push("a turn whose last model call finished is finish_reason " + JSON.stringify(r.choices?.[0]?.finish_reason));
if (r.mindstone?.cutOff !== undefined) bad.push("a turn whose last model call finished says it was cut off: " + JSON.stringify(r.mindstone?.cutOff));
if (!String(r.choices?.[0]?.message?.content ?? "").endsWith("The note says hello.")) bad.push("the content is " + JSON.stringify(r.choices?.[0]?.message?.content));
' || fail "a turn whose earlier model call failed and whose last one finished is answered as a cut-off turn"
[[ -f "${STUB_FLAGS}/failed-once" ]] || fail "the earlier call of the retried turn never failed"
[[ "$(( $(grep -c '"afterTool":true' "${STUB_LOG}") - after_tool_before ))" -eq 2 ]] || fail "the retried turn did not make exactly two calls after the tool: the failed one and its retry"

# 7. A streamed turn stopped from another surface before it wrote any reply (`chat.abort`): the client asked for
# a stream, so it gets one that ends saying the reply stopped, as before #551, not a JSON error status.
touch "${STUB_FLAGS}/hold"
HOLD_SESSION="smoke-hold-session"
held_calls() { wc -l <"${STUB_LOG}"; }
held_before="$(held_calls)"
URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin" }, body: JSON.stringify({ model: "mindstone/default", stream: true, metadata: { sessionKey: "smoke-hold-session" }, messages: [{ role: "user", content: "What does the note say?" }] }), signal: AbortSignal.timeout(120000) });
const chunks = []; let buffer = "", done = false, finish = null; const decoder = new TextDecoder();
for await (const part of response.body) {
  buffer += decoder.decode(part, { stream: true });
  let at;
  while ((at = buffer.indexOf("\n\n")) >= 0) {
    const data = buffer.slice(0, at).replace(/^data: /, ""); buffer = buffer.slice(at + 2);
    if (data === "[DONE]") { done = true; continue; }
    const choice = JSON.parse(data).choices[0];
    if (choice.finish_reason) finish = choice.finish_reason;
    if (choice.delta.content) chunks.push(choice.delta.content);
  }
}
fs.writeFileSync(process.argv[1], JSON.stringify({ status: response.status, type: response.headers.get("content-type"), text: chunks.join(""), done, finish }));' "${OUT}/hold-stream.json" &
hold_pid=$!
for _ in $(seq 1 250); do [[ "$(held_calls)" != "${held_before}" ]] && break; sleep 0.2; done
[[ "$(held_calls)" != "${held_before}" ]] || fail "the held turn never reached the provider"
[[ "$(curl -s -o "${OUT}/hold-abort.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d "{\"sessionKey\":\"${HOLD_SESSION}\"}" "${URL}/chat/abort")" == "202" ]] || fail "chat/abort did not take the stopped turn's session"
wait "${hold_pid}" || fail "the stopped streamed turn never ended: $(cat "${OUT}/hold-abort.json")"
rm "${STUB_FLAGS}/hold"
check hold-stream '
if (r.status !== 200 || !/text\/event-stream/.test(r.type)) bad.push("a turn stopped before its reply was answered " + r.status + " " + r.type + ", not a stream");
if (r.text !== "[The reply stopped here: the turn failed before it was finished.]") bad.push("the stream is " + JSON.stringify(r.text));
if (!r.done) bad.push("the stream has no [DONE]");
' || fail "a streamed turn stopped before it wrote anything no longer ends with the line saying the reply stopped"

# 8. The same turn on the other surfaces that answer with the run's result: `/chat/send` (and so an
# `/agents/<id>/runs` answer and RPC `chat.send`) carries the cut-off flag too, beside the reply.
[[ "$(curl -s --max-time 120 -o "${OUT}/cut-send.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d '{"text":"What does the note say?"}' "${URL}/chat/send")" == "200" ]] || fail "a cut-off turn was not answered by /chat/send: $(head -c 300 "${OUT}/cut-send.json")"
check cut-send '
if (r.cutOff !== true) bad.push("/chat/send does not say the turn was cut off: " + JSON.stringify(r.cutOff));
if (r.entry?.text !== "Let me read the note first.") bad.push("/chat/send answers with " + JSON.stringify(r.entry?.text));
' || fail "/chat/send does not answer a cut-off turn with the flag beside the reply"

# 9. The same turn on `/agents/<id>/runs`, which answers with the run's own result: the cut-off flag rides
# on it beside the reply. A turn whose model never answered is not that shape: it keeps answering with an
# error status, `ok: false` and `code: "model_call_failed"`, and carries no cut-off flag.
[[ "$(runs cut-runs "What does the note say?")" == "200" ]] || fail "/agents/<id>/runs: a cut-off turn was answered $(status_of cut-runs): $(head -c 300 "${OUT}/cut-runs.json")"
check cut-runs '
if (r.ok !== true) bad.push("the run does not say it succeeded: " + JSON.stringify(r.ok));
if (r.cutOff !== true) bad.push("the run does not say the turn was cut off: " + JSON.stringify(r.cutOff));
if (r.entry?.role !== "assistant") bad.push("the run answers with no assistant entry: " + JSON.stringify(r.entry?.role));
if (r.entry?.text !== "Let me read the note first.") bad.push("the run\u0027s assistant entry is " + JSON.stringify(r.entry?.text));
' || fail "/agents/<id>/runs does not answer a cut-off turn with the flag beside the reply"
touch "${STUB_FLAGS}/failFirst"
runs_code="$(runs failed-runs "What does the note say?")"
rm "${STUB_FLAGS}/failFirst"
[[ "${runs_code}" != "200" ]] || fail "/agents/<id>/runs answered a turn whose model never answered $(status_of failed-runs), not an error status: $(head -c 300 "${OUT}/failed-runs.json")"
check failed-runs '
if (r.ok !== false) bad.push("the failed run says ok is " + JSON.stringify(r.ok));
if (r.code !== "model_call_failed") bad.push("the failed run does not say why: " + JSON.stringify(r.code));
if (r.cutOff !== undefined) bad.push("the failed run says it was cut off: " + JSON.stringify(r.cutOff));
if (r.entry?.role === "assistant") bad.push("the failed run answers with an assistant entry");
' || fail "/agents/<id>/runs no longer answers a turn whose model never answered with code model_call_failed (#147)"

# The cut-off turn's reply is stored as what the turn wrote, with no line of the gateway's (#147): the
# streamed line and the cut-off field are for the client, not part of the reply.
node --input-type=module -e '
import fs from "node:fs";
import path from "node:path";
const dir = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } }; walk(dir);
const texts = [];
// The three cut-off turns replies: the retry turn is left out, it holds the answer as well.
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) { if (!line.trim()) continue; try { const e = JSON.parse(line); if (e.role === "assistant" && typeof e.text === "string" && e.text.includes("Let me read the note first") && !e.text.includes("The note says hello.")) texts.push(e.text); } catch {} }
if (texts.length < 3) { console.error("only " + texts.length + " stored replies for the three cut-off turns"); process.exit(1); }
for (const text of texts) if (text !== "Let me read the note first.") { console.error("a stored reply is " + JSON.stringify(text)); process.exit(1); }
' || fail "a cut-off turn's stored reply is not the text the turn wrote"

echo "PASS: a turn whose last model call failed is cut off on both answer paths, and a finished turn is still stop"
