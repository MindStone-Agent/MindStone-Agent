#!/usr/bin/env bash
# Stop smoke: when the client of a chat-completions request goes away before the reply has ended
# (Stop in the Console, a closed tab, a dropped connection), the turn it was waiting for is stopped.
#   - a streamed turn whose client leaves: the model call is cut short, not read to its end
#   - the conversation is free at once: the next message is answered without waiting for the old reply
#   - the same for a request without stream
#   - a turn in another conversation, running at the same time, is not touched; nor is another
#     request on the same conversation, whichever of the two is the one that is stopped
#   - a turn whose client stays is answered whole, and is not counted as stopped
#   - the stopped turn's question is still in the conversation the model is sent next, and so is
#     the part of a streamed reply that had been shown; a request without stream had shown nothing
#   - the shown part is in the gateway transcript as the turn's reply, marked as stopped
#   - a turn stopped while a delegated child runs (#177) stops the child: its model call is cut short,
#     no session lock is left, and the conversation answers the next message at once
#   - a streamed turn stopped before the model wrote anything: the client was sent nothing, no reply
#     is stored, the next message is answered, and the same question again takes the stopped turn back
# A stub OpenAI-compatible provider on base+54 writes slowly; the gateway is on base+53. Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-chat-stop-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 53))"
STUB_PORT="$((SMOKE_PORT_BASE + 54))"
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
echo "== Stop smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
: >"${STUB_LOG}"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
echo "the note says hello" >"${TEMP_RUNTIME}/work/note.txt"
STUB_CTL="${TEMP_RUNTIME}/stub.ctl"
echo '{}' >"${STUB_CTL}"
fail() { echo "FAIL: $*" >&2; echo "--- stub log" >&2; cat "${STUB_LOG}" >&2 || true; echo "--- gateway log" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

WORK="${TEMP_RUNTIME}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "gatewayBuiltinTools": ["read"], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider. A question that starts with "slow" is answered with 80 words, one every 100 ms (8 s
# in all); any other question is answered at once. Each call is written down: when it starts, with the
# user and assistant messages it was sent; when it has written its last word ("done"); or when the caller
# closed the connection first ("cut", with how many words had been written).
# A question that starts with "tool" is a turn in two model calls, when the control file says
# {"tools": true}: the first writes a sentence that ends in a backtick and calls the read tool; the
# second, after the tool result, writes the 80 slow words, or with {"tools": true, "wait": true}
# writes nothing for eight seconds. Without that in the control file such a question is answered at once.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" WORK="${TEMP_RUNTIME}/work" node -e '
const fs = require("fs");
const log = (line) => fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(line) + "\n");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const seen = (Array.isArray(body.messages) ? body.messages : []).filter((m) => m.role === "user" || m.role === "assistant").map((m) => m.role + ":" + text(m));
    const asked = (seen.filter((s) => s.startsWith("user:")).at(-1) || "user:").slice(5);
    log({ at: "start", asked, seen });
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    const finish = () => { res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); log({ at: "done", asked }); };
    let ctl = {}; try { ctl = JSON.parse(fs.readFileSync(process.env.STUB_CTL, "utf8")); } catch {}
    const toolTurn = asked.startsWith("tool") && ctl.tools === true;
    const afterTool = (Array.isArray(body.messages) ? body.messages : []).some((m) => m.role === "tool");
    // {"delegate": true}: a question that starts with "delegate" calls the delegate tool (#177), handing
    // "slow child" to the same agent; the model call of that child is then the slow 80 words.
    const delegateTurn = asked.startsWith("delegate") && ctl.delegate === true;
    if (delegateTurn && !afterTool) {
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_d1", type: "function", function: { name: "delegate", arguments: JSON.stringify({ agent: "default", task: "slow child" }) } }] }, null));
      res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return;
    }
    if (delegateTurn) { res.write(chunk({ role: "assistant", content: "delegated reply" }, null)); finish(); return; }
    if (toolTurn && !afterTool) {
      res.write(chunk({ role: "assistant", content: "I will read `note.txt`" }, null));
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: process.env.WORK + "/note.txt" }) } }] }, null));
      res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return;
    }
    if (toolTurn && ctl.wait === true) { const held = setTimeout(finish, 8000); res.on("close", () => clearTimeout(held)); return; }
    // A question that starts with "hold" gets no word for eight seconds, when the control file says {"hold": true}.
    if (asked.startsWith("hold") && ctl.hold === true) { let ended = false; const held = setTimeout(() => { ended = true; finish(); }, 8000); res.on("close", () => { if (ended) return; clearTimeout(held); log({ at: "cut", asked, words: 0 }); }); return; }
    // A question that starts with "empty" gets no text, and the call ends on its length.
    if (asked.startsWith("empty")) { res.write(chunk({ role: "assistant", content: "" }, null)); res.write(chunk({}, "length")); res.end("data: [DONE]\n\n"); log({ at: "done", asked }); return; }
    if (!asked.startsWith("slow") && !toolTurn) { res.write(chunk({ role: "assistant", content: "quick reply to: " + asked }, null)); finish(); return; }
    let words = 0, over = false;
    const timer = setInterval(() => {
      words += 1;
      res.write(chunk(words === 1 ? { role: "assistant", content: "word1 " } : { content: "word" + words + " " }, null));
      if (words === 80) { over = true; clearInterval(timer); finish(); }
    }, 100);
    res.on("close", () => { if (over) return; over = true; clearInterval(timer); log({ at: "cut", asked, words }); });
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

URL="${URL}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node --input-type=module <<'JS' || fail "a stopped turn (see above)"
import fs from "node:fs";
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const U = (content) => ({ role: "user", content });
const stubLog = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
// Waits until the stub has written down a line that matches, and returns it with its place in the log.
async function logged(label, match, withinMs = 6000) {
  const until = Date.now() + withinMs;
  for (;;) {
    const lines = stubLog();
    const index = lines.findIndex(match);
    if (index >= 0) return { index, line: lines[index] };
    if (Date.now() > until) fail(label + ": the provider never recorded it. Its log:\n" + lines.map((l) => JSON.stringify({ at: l.at, asked: l.asked, words: l.words })).join("\n"));
    await sleep(50);
  }
}
const request = (conversation, messages, options = {}) => fetch(process.env.URL + "/v1/chat/completions", {
  method: "POST",
  headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation },
  body: JSON.stringify({ model: "mindstone/default", messages, ...(options.stream ? { stream: true } : {}) }),
  signal: options.signal ?? AbortSignal.timeout(60000),
});
async function answer(label, conversation, messages) {
  const response = await request(conversation, messages);
  const body = await response.json();
  if (response.status !== 200) fail(label + ": status " + response.status + " " + JSON.stringify(body).slice(0, 300));
  return body.choices[0].message.content;
}
// A streamed turn that the client leaves after it has seen `chunks` pieces of text.
async function streamedThenStopped(conversation, messages, chunks = 3, afterStart = () => undefined) {
  const stop = new AbortController();
  const response = await request(conversation, messages, { stream: true, signal: stop.signal });
  await afterStart();
  if (response.status !== 200) fail("a streamed turn: status " + response.status);
  const reader = response.body.getReader(); const decoder = new TextDecoder();
  let got = 0, buffered = "";
  while (got < chunks) {
    const { value, done } = await reader.read();
    if (done) fail("the stream ended before " + chunks + " pieces of text arrived: " + JSON.stringify(buffered.slice(0, 600)));
    buffered += decoder.decode(value, { stream: true });
    got = (buffered.match(/"content":"[^"]/g) || []).length;
  }
  stop.abort();
  await reader.cancel().catch(() => undefined);
}

// --- A streamed turn, stopped: the model call is cut short and the conversation is free at once.
const s1 = U("slow one");
await streamedThenStopped("conv-stream", [s1]);
const cut = await logged("a streamed turn that was stopped", (l) => l.at === "cut" && l.asked === "slow one");
if (!(cut.line.words >= 3 && cut.line.words < 60)) fail("the model call of a stopped turn was not cut short: " + cut.line.words + " of 80 words written");
let reply = await answer("the message after a stop", "conv-stream", [s1, U("next")]);
if (reply !== "quick reply to: next") fail("the message after a stop was answered with " + JSON.stringify(reply));
let lines = stubLog();
if (lines.some((l) => l.at === "done" && l.asked === "slow one")) fail("the stopped turn's model call ran to its end");
const next = lines.find((l) => l.at === "start" && l.asked === "next");
// The stopped question is still in the conversation the model is sent, once, and after it the part
// of the reply that had been shown: at least the three pieces the client read, and nothing the model did not write.
const allWords = Array.from({ length: 80 }, (_, i) => "word" + (i + 1)).join(" ");
const keptReply = (next.seen[1] ?? "").replace(/^assistant:/, "");
if (next.seen.length !== 3 || next.seen[0] !== "user:slow one" || next.seen[2] !== "user:next" || !next.seen[1].startsWith("assistant:word1 word2 word3") || !allWords.startsWith(keptReply) || keptReply.split(" ").length > 60) fail("after a stop the model was sent " + JSON.stringify(next.seen));
// The client goes on, holding the part it was shown: an ordinary turn, with the part still there.
reply = await answer("going on after a stop", "conv-stream", [s1, { role: "assistant", content: keptReply }, U("next"), { role: "assistant", content: "quick reply to: next" }, U("and then")]);
const then = stubLog().find((l) => l.at === "start" && l.asked === "and then");
if (JSON.stringify(then.seen) !== JSON.stringify(["user:slow one", "assistant:" + keptReply, "user:next", "assistant:quick reply to: next", "user:and then"])) fail("going on after a stop the model was sent " + JSON.stringify(then.seen));

// --- The same without stream: the client gives up on the request.
const giveUp = new AbortController();
const pending = request("conv-plain", [U("slow two")], { signal: giveUp.signal }).then(() => "answered", () => "gone");
await logged("a turn without stream", (l) => l.at === "start" && l.asked === "slow two");
await sleep(400);
giveUp.abort();
if (await pending !== "gone") fail("control: the request without stream was answered before it was given up");
const cut2 = await logged("a turn without stream that was given up", (l) => l.at === "cut" && l.asked === "slow two");
if (!(cut2.line.words < 60)) fail("the model call of a given-up request was not cut short: " + cut2.line.words + " words");
reply = await answer("the message after a given-up request", "conv-plain", [U("slow two"), U("next two")]);
if (reply !== "quick reply to: next two") fail("the message after a given-up request was answered with " + JSON.stringify(reply));
// A request without stream had shown nothing: nothing is kept as its reply.
const nextTwo = stubLog().find((l) => l.at === "start" && l.asked === "next two");
if (nextTwo.seen.some((m) => m.startsWith("assistant:"))) fail("a request without stream that was given up left a reply in the session: " + JSON.stringify(nextTwo.seen));

// --- Another conversation's turn, running at the same time, is not touched; and a turn whose client stays is whole.
const other = answer("another conversation", "conv-other", [U("slow three")]);
await logged("the other conversation's turn", (l) => l.at === "start" && l.asked === "slow three");
await streamedThenStopped("conv-stream-2", [U("slow four")]);
await logged("the second stopped turn", (l) => l.at === "cut" && l.asked === "slow four");
const whole = await other;
const want = Array.from({ length: 80 }, (_, i) => "word" + (i + 1)).join(" ");
if (whole !== want) fail("a turn in another conversation was not answered whole while one was stopped: " + JSON.stringify(whole.slice(0, 80)) + " (" + whole.split(" ").length + " words)");
lines = stubLog();
if (!lines.some((l) => l.at === "done" && l.asked === "slow three") || lines.some((l) => l.at === "cut" && l.asked === "slow three")) fail("the other conversation's model call was cut");
// Two requests on one conversation: only the one whose client leaves is stopped.
// The one that is waiting is stopped; the one that is running is answered whole.
const running = answer("the running request of two", "conv-same-1", [U("slow six")]);
await logged("the running request of two", (l) => l.at === "start" && l.asked === "slow six");
const waiting = new AbortController();
const waited = request("conv-same-1", [U("slow seven")], { signal: waiting.signal }).then(() => "answered", () => "gone");
await sleep(400);
waiting.abort();
if (await waited !== "gone") fail("control: the waiting request was answered before it was given up");
if (await running !== want) fail("a running request was not answered whole when a waiting one on its conversation was stopped");
// The one that is running is stopped; the one that is waiting is answered whole.
let second;
await streamedThenStopped("conv-same-2", [U("slow eight")], 12, async () => {
  await logged("the running request that will be stopped", (l) => l.at === "start" && l.asked === "slow eight");
  second = answer("the waiting request of two", "conv-same-2", [U("slow nine")]);
  await sleep(300);
});
await logged("the stopped running request", (l) => l.at === "cut" && l.asked === "slow eight");
if (await second !== want) fail("a waiting request was not answered whole after the running one on its conversation was stopped");
// --- A turn in two model calls, stopped in the second: the first message and the tool result are in the
// session already, so only the second call's shown text is added. The first message ends in a backtick,
// which the stream holds back until more text comes; it still belongs to the first message.
const ctl = (orders) => fs.writeFileSync(process.env.STUB_CTL, JSON.stringify(orders));
const A = (content) => ({ role: "assistant", content });
ctl({ tools: true });
await streamedThenStopped("conv-tool", [U("tool one")], 4);
await logged("the second call of a tool turn, stopped", (l) => l.at === "cut" && l.asked === "tool one");
ctl({});
reply = await answer("the message after a stopped tool turn", "conv-tool", [U("tool one"), U("next")]);
const afterToolTurn = stubLog().find((l) => l.at === "start" && l.asked === "next" && l.seen[0] === "user:tool one");
const cutPart = (afterToolTurn?.seen[2] ?? "").replace(/^assistant:/, "");
if (afterToolTurn?.seen.length !== 4 || afterToolTurn.seen[1] !== "assistant:I will read `note.txt`" || !/^word1( word\d+)*$/.test(cutPart) || !allWords.startsWith(cutPart) || afterToolTurn.seen[3] !== "user:next") fail("after a tool turn stopped in its second call the model was sent " + JSON.stringify(afterToolTurn?.seen));

// --- A streamed regenerate stopped after its first message was shown, while the second call had
// written nothing yet: the shown message is the reply the client now holds, so the regenerate stands.
// The reply it replaced is gone from what the model is sent, and nothing is added (the first message
// is in the session whole).
const r1 = await answer("a first turn", "conv-regen-tool", [U("first")]);
const r2 = await answer("a second turn, answered at once", "conv-regen-tool", [U("first"), A(r1), U("tool two")]);
ctl({ tools: true, wait: true });
await streamedThenStopped("conv-regen-tool", [U("first"), A(r1), U("tool two")], 1);
ctl({});
await sleep(300);
reply = await answer("the message after it", "conv-regen-tool", [U("first"), A(r1), U("tool two"), A("I will read `note.txt`"), U("after")]);
const afterRegen = stubLog().find((l) => l.at === "start" && l.asked === "after");
if (JSON.stringify(afterRegen?.seen) !== JSON.stringify(["user:first", "assistant:" + r1, "user:tool two", "assistant:I will read `note.txt`", "user:after"])) fail("after a streamed regenerate stopped past its first message the model was sent " + JSON.stringify(afterRegen?.seen) + " (the old reply was " + JSON.stringify(r2) + ")");

// --- A streamed turn stopped before the model has written anything (Stop pressed before the first
// token). The gateway has sent nothing by then, not even the response's status line, so the client's
// request ends with the client's own abort and no frame. No reply is stored for the turn, and the
// question stays in the conversation, once.
async function stoppedBeforeText(conversation, messages, asked) {
  ctl({ hold: true });
  const early = new AbortController();
  let answeredAt;
  const ended = request(conversation, messages, { stream: true, signal: early.signal }).then((response) => { answeredAt = response.status; return response.text().then(() => "read to its end", () => "cut after its start"); }, () => "gone before any answer");
  await logged("a turn stopped before any text", (l) => l.at === "start" && l.asked === asked);
  await sleep(400);
  if (answeredAt !== undefined) fail("control: a streamed turn was answered (" + answeredAt + ") before the model wrote anything");
  early.abort();
  const how = await ended;
  if (how !== "gone before any answer") fail("a streamed turn stopped before any text: the client's request was " + how);
  const cutEarly = await logged("the model call of a turn stopped before any text", (l) => l.at === "cut" && l.asked === asked);
  if (cutEarly.line.words !== 0) fail("control: the model had written " + cutEarly.line.words + " words before the stop");
  ctl({});
  await sleep(300);
}
await stoppedBeforeText("conv-early", [U("hold one")], "hold one");
reply = await answer("the message after a turn stopped before any text", "conv-early", [U("hold one"), U("next early")]);
if (reply !== "quick reply to: next early") fail("the message after a turn stopped before any text was answered with " + JSON.stringify(reply));
const nextEarly = stubLog().find((l) => l.at === "start" && l.asked === "next early");
if (JSON.stringify(nextEarly.seen) !== JSON.stringify(["user:hold one", "user:next early"])) fail("after a turn stopped before any text the model was sent " + JSON.stringify(nextEarly.seen));
// The same question again (a regenerate): the stopped turn is taken back, and the model is sent the question once.
await stoppedBeforeText("conv-early-2", [U("hold two")], "hold two");
reply = await answer("a regenerate after a turn stopped before any text", "conv-early-2", [U("hold two")]);
if (reply !== "quick reply to: hold two") fail("a regenerate after a turn stopped before any text was answered with " + JSON.stringify(reply));
const againEarly = stubLog().filter((l) => l.at === "start" && l.asked === "hold two").at(-1);
if (JSON.stringify(againEarly.seen) !== JSON.stringify(["user:hold two"])) fail("a regenerate after a turn stopped before any text sent the model " + JSON.stringify(againEarly.seen));

// A streamed turn read to its end is not a stop.
const full = await request("conv-full", [U("quick five")], { stream: true });
const fullText = await full.text();
if (!fullText.includes("quick reply to: quick five") || !fullText.trimEnd().endsWith("data: [DONE]")) fail("a streamed turn read to its end: " + JSON.stringify(fullText.slice(-200)));
// --- A turn whose client goes away while a delegated child is running (#177): every child is stopped,
// its model call cut short, and no child run is left holding a session; the conversation answers at once.
const configFile = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
// Self-delegation is offered only when routing.delegation.agents names the agent.
const withExtensions = (on) => { const c = JSON.parse(fs.readFileSync(configFile, "utf8")); c.routing.pi.noExtensions = !on; if (on) c.routing.delegation = { agents: ["default"] }; else delete c.routing.delegation; fs.writeFileSync(configFile, JSON.stringify(c, null, 2)); };
withExtensions(true);
ctl({ delegate: true });
const leave = new AbortController();
const delegating = await request("conv-delegate", [U("delegate this")], { stream: true, signal: leave.signal });
if (delegating.status !== 200) fail("a delegating turn: status " + delegating.status);
await logged("the delegated child's model call", (l) => l.at === "start" && l.asked === "slow child");
await sleep(400);
leave.abort();
await delegating.body?.cancel().catch(() => undefined);
await logged("the delegated child's model call, cut short", (l) => l.at === "cut" && l.asked === "slow child", 4000);
if (stubLog().some((l) => l.at === "done" && l.asked === "slow child")) fail("the delegated child's model call ran to its end after the client left");
ctl({});
const childFreed = Date.now();
reply = await answer("the message after a stopped delegation", "conv-delegate", [U("delegate this"), U("after delegate")]);
if (reply !== "quick reply to: after delegate" || Date.now() - childFreed > 4000) fail("the conversation was not free after a stopped delegation: " + JSON.stringify(reply));
await sleep(300);
const locks = [];
const walkLocks = (dir) => { for (const entry of fs.readdirSync(dir, { withFileTypes: true })) { const path = dir + "/" + entry.name; if (entry.isDirectory()) walkLocks(path); else if (entry.name.endsWith(".lock")) locks.push(path); } };
walkLocks(process.env.MINDSTONE_AGENT_RUNTIME_DIR);
if (locks.length) fail("a session lock is left after a stopped delegation: " + locks.join(", "));
withExtensions(false);

const cuts = stubLog().filter((l) => l.at === "cut").map((l) => l.asked).sort();
if (JSON.stringify(cuts) !== JSON.stringify(["hold one", "hold two", "slow child", "slow eight", "slow four", "slow one", "slow two", "tool one"])) fail("model calls cut short: " + JSON.stringify(cuts));
if (stubLog().some((l) => l.asked === "slow seven")) fail("a request that was stopped while it waited still reached the model");
console.log("stop checks passed");
JS

# Each stop is in the gateway log, and only those.
STOPS="$(grep -c 'the client went away before the reply ended' "${TEMP_RUNTIME}/gateway.log" || true)"
[[ "${STOPS}" == "10" ]] || fail "expected 10 stops in the gateway log (one the delegating turn), found ${STOPS}"

# A streamed turn stopped before any text leaves no reply in the gateway transcript, empty or otherwise:
# the two conversations hold the two answers that came after, and a failure event for each stopped turn.
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME + "/mindstone");
const replies = []; let failed = 0;
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  if (typeof e.sessionKey !== "string" || !/conv-early/.test(e.sessionKey)) continue;
  if (e.role === "assistant") replies.push(String(e.text));
  if (e.role === "event" && e.metadata && e.metadata.event === "routing_failed") failed += 1;
}
if (JSON.stringify(replies.sort()) !== JSON.stringify(["quick reply to: hold two", "quick reply to: next early"])) { console.error("the replies stored for the conversations stopped before any text: " + JSON.stringify(replies)); process.exit(1); }
if (failed !== 2) { console.error(failed + " failure events for the 2 turns stopped before any text"); process.exit(1); }
' || fail "a streamed turn stopped before any text left a reply in the transcript"
# The part of a streamed reply that was shown is in the transcript as that turn's reply, marked as
# stopped: one for each streamed turn that was stopped after text (slow one, slow four, slow eight, and
# the two tool turns). The tool turn stopped in its second call holds both of its parts there.
KEPT="$(find "${TEMP_RUNTIME}/mindstone" -name '*.jsonl' -exec grep -h '"stopped": \?true' {} + 2>/dev/null | grep -c '"role": \?"assistant"' || true)"
[[ "${KEPT}" == "5" ]] || fail "expected 5 stopped replies in the transcripts, found ${KEPT}"
find "${TEMP_RUNTIME}/mindstone" -name '*.jsonl' -exec grep -h '"stopped": \?true' {} + | grep -q 'I will read `note.txt`\\n\\nword1' || fail "the transcript's stopped reply of the tool turn does not hold both parts"
[[ "$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log")" == "2" ]] || fail "expected two turns taken back (the stopped streamed regenerate that stands, and the regenerate after a turn stopped before any text), found $(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log")"
grep -q 'could not be kept in the session' "${TEMP_RUNTIME}/gateway.log" && fail "a stopped reply could not be kept in the session"

# The `pi` routing mode (#260): a stopped turn is not a model that returned no text. The gateway is
# started again in that mode. A turn without stream whose client goes away while the model has written
# nothing is stopped and not recorded as a no-text failure; a turn whose model ends with no text is one
# (the control: the check is live in this mode), and the owner is told its stop reason.
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["routing"]["mode"] = "pi"
p.write_text(json.dumps(c, indent=2) + "\n")
PY
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway-pi.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done
URL="${URL}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node --input-type=module <<'JS' || fail "the pi routing mode (see above)"
import fs from "node:fs";
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const stubLog = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const request = (conversation, text, signal) => fetch(process.env.URL + "/v1/chat/completions", {
  method: "POST",
  headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation },
  body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }),
  signal: signal ?? AbortSignal.timeout(60000),
});
fs.writeFileSync(process.env.STUB_CTL, JSON.stringify({ hold: true }));
const early = new AbortController();
const ended = request("conv-pi-stop", "hold pi", early.signal).then(() => "answered", () => "gone");
for (let i = 0; !stubLog().some((l) => l.at === "start" && l.asked === "hold pi"); i++) { if (i > 120) fail("the pi-mode turn never reached the model"); await sleep(50); }
await sleep(400);
early.abort();
if (await ended !== "gone") fail("control: the pi-mode turn was answered before it was stopped");
for (let i = 0; !stubLog().some((l) => l.at === "cut" && l.asked === "hold pi"); i++) { if (i > 120) fail("the pi-mode turn's model call was not cut short"); await sleep(50); }
fs.writeFileSync(process.env.STUB_CTL, "{}");
await sleep(500);
// The control: a model that ends with no text, on a "length" stop.
const empty = await request("conv-pi-empty", "empty pi");
const body = await empty.json();
if (empty.status !== 500 || body.error?.message !== "the model returned no text (stop reason: length)") fail("control: a pi-mode model that ended with no text was answered " + empty.status + " " + JSON.stringify(body).slice(0, 300));
console.log("pi-mode checks passed");
JS
grep -q 'the client went away before the reply ended' "${TEMP_RUNTIME}/gateway-pi.log" || fail "control: the pi-mode stop is not in the gateway log"
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME + "/mindstone");
const noText = { "conv-pi-stop": 0, "conv-pi-empty": 0 };
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  const conversation = Object.keys(noText).find((key) => typeof e.sessionKey === "string" && e.sessionKey.includes(key));
  if (conversation && e.role === "event" && e.metadata?.event === "routing_failed" && /^the model returned no text/.test(String(e.text))) noText[conversation] += 1;
}
if (noText["conv-pi-stop"] !== 0) { console.error("a stopped pi-mode turn was recorded as a model that returned no text"); process.exit(1); }
if (noText["conv-pi-empty"] !== 1) { console.error("control: " + noText["conv-pi-empty"] + " no-text failures recorded for the pi-mode turn whose model ended with no text"); process.exit(1); }
' || fail "a stopped pi-mode turn"
# The route log names a model that wrote nothing without its stop reason, so the stopped turn and the control
# turn would read alike: only the control's line may be there.
[[ "$(grep -c 'failed (pi/[^)]*): the model returned no text$' "${TEMP_RUNTIME}/gateway-pi.log")" == "1" ]] || fail "the gateway log has the stopped pi-mode turn as a model that returned no text, or not the control turn's line"

echo "PASS: a chat turn whose client goes away is stopped (streamed or not): its model call is cut short, the conversation answers the next message at once with the stopped question and the shown part of the reply still in it, a turn in another conversation and another request on the same conversation are untouched, a streamed turn stopped before any text is sent nothing and stores no reply, a turn read to its end is not a stop, and in the pi routing mode a stopped turn is not a model that returned no text"
