#!/usr/bin/env bash
# Streamed chat completions smoke (#209): with stream:true the reply goes out as the model writes it.
#   - text arrives in many chunks spread over time, not as one chunk at the end
#   - text written before a tool call is shown and kept, with an empty line before what follows
#   - a proposal block is never shown; what was shown is exactly what is stored
#   - a turn that fails after text was shown keeps the text and ends with a line saying it stopped, then [DONE]
#   - a model call that breaks off and is retried is not shown twice; a retry that says something
#     else follows the broken-off text; either way the stored reply is what was shown
#   - line breaks and spaces that arrive as deltas of their own are kept
#   - a provider that fails before any text ends the stream with the line saying the reply stopped
#   - without stream the answer is JSON, as before
#   - the filter that decides what may be shown, checked against the proposal stripper over random replies
# A stub OpenAI-compatible provider on base+48 answers Pi; the gateway is on base+47. Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-chat-stream-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 47))"
STUB_PORT="$((SMOKE_PORT_BASE + 48))"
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
echo "== Streamed chat completions smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# The filter on its own: over random replies cut at random places, what it shows is always the start of
# the stored reply (proposal blocks out), and the whole of it at the end.
node --input-type=module <<'JS' || { echo "FAIL: the reply stream filter" >&2; exit 1; }
import { ReplyStreamFilter, assistantPartText, extractActionProposals } from "./packages/mindstone-core/dist/index.js";
let seed = 7; const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
const pick = (a) => a[Math.floor(rnd() * a.length)];
const P = (k, body) => "```mindstone-" + k + "-proposal\n" + body + "\n```";
const pieces = [
  "Hello there.", "Here is a list:\n- one\n- two", "Use `npm test` to run it.", "  indented text", "",
  "```js\nconst a = `x`;\nconsole.log(a);\n```", "~~~\nplain tilde block\n~~~", "```\nbare fence\n```",
  P("memory", '{"path":"a.md","content":"x"}'), P("skill", '{"id":"s","label":"l","description":"d"}'),
  "```\nmindstone-memory-proposal\n{\"path\":\"b.md\",\"content\":\"y\"}\n```",
  "Text then a block ```mindstone-memory-proposal\n{\"path\":\"c.md\",\"content\":\"z\"}\n```",
  "```mindstone-memory-proposal\n{\"path\":\"never.md\"", "````md\n```mindstone-memory-proposal\n{}\n```\n````",
  "A line ending in backticks ```", "``", "~~ strike ~~", "trailing spaces   ", "\n\n", "`", "code: ```inline``` done",
  "```mindstone-calendar-proposal\n{\"operation\":\"create\"}```", "x ```mindstone-", "```python", "end.",
  "~~~mindstone-memory-proposal\n{\"path\":\"t.md\",\"content\":\"t\"}\n~~~", "~~~ ```mindstone-memory-proposal\n{}\n```\n~~~",
  "Windows line.\r\nNext line.\r\n", "Saving this now. ```mindstone-memory-proposal\r\n{\"path\":\"w.md\",\"content\":\"w\"}\r\n```\r\nRest.\r\n",
  "```mindstone-skill-proposal\r\n{\"id\":\"s\"}\r\n```", "- ```mindstone-memory-proposal\r", "\r\n", " ",
];
let fails = 0, runs = 0, lagMax = 0;
for (let n = 0; n < 4000; n++) {
  const segs = Array.from({ length: 1 + Math.floor(rnd() * 3) }, () => Array.from({ length: 1 + Math.floor(rnd() * 6) }, () => pick(pieces)).join(pick(["\n", "\n\n", " ", ""])));
  // Each part as it is stored (#416): leading blank lines and trailing whitespace go, a first line's indent stays.
  const joined = segs.map((s) => assistantPartText(s)).filter(Boolean).join("\n\n");
  const final = extractActionProposals(joined).text;
  const f = new ReplyStreamFilter(); let shown = "", ok = true;
  for (const seg of segs) {
    let i = 0;
    while (i < seg.length) { const k = 1 + Math.floor(rnd() * 9); shown += f.push(seg.slice(i, i + k)); i += k; if (!final.startsWith(shown)) { ok = false; break; } }
    if (!ok) break; f.segmentBreak();
  }
  if (ok) { shown += f.finish(final); if (shown !== final || f.diverged) ok = false; }
  runs++; if (!ok) { fails++; if (fails <= 3) console.log("FAIL", JSON.stringify(segs), "\nshown:", JSON.stringify(shown), "\nfinal:", JSON.stringify(final)); }
}
// Prose lag: how far behind the raw text plain prose is shown.
const prose = "The quick brown fox jumps over the lazy dog. ".repeat(40); const g = new ReplyStreamFilter(); let s2 = "";
for (let i = 0; i < prose.length; i += 4) { s2 += g.push(prose.slice(i, i + 4)); lagMax = Math.max(lagMax, Math.min(i + 4, prose.length) - s2.length); }
const code = "```js\n" + "const x = 1;\n".repeat(30); const h = new ReplyStreamFilter(); let s3 = "";
for (let i = 0; i < code.length; i += 5) s3 += h.push(code.slice(i, i + 5));
// A part that fails and is retried: the repeated start is shown once.
const r = new ReplyStreamFilter(); let s4 = r.push("First part."); r.segmentBreak();
s4 += r.push("The answer is fo"); r.segmentBreak({ failed: true });
s4 += r.push("The ans"); r.segmentBreak({ failed: true });
for (const piece of ["The an", "swer is forty", "-two."]) s4 += r.push(piece);
r.segmentBreak(); s4 += r.finish("First part.\n\nThe answer is forty-two.");
if (s4 !== "First part.\n\nThe answer is forty-two." || r.diverged) { fails++; console.log("FAIL retry:", JSON.stringify(s4)); }
// A retry that says something else is a part of its own.
const d = new ReplyStreamFilter(); let s5 = d.push("Old start"); d.segmentBreak({ failed: true }); s5 += d.push("Ol"); s5 += d.push("ive branch"); d.segmentBreak();
if (s5 !== "Old start\n\nOlive branch") { fails++; console.log("FAIL diverging retry:", JSON.stringify(s5)); }
// A retry shorter than the broken-off part it repeats is a part of its own.
const sh = new ReplyStreamFilter(); let s6 = sh.push("The long first try"); sh.segmentBreak({ failed: true }); s6 += sh.push("The long"); sh.segmentBreak(); s6 += sh.finish(sh.raw);
if (sh.raw !== "The long first try\n\nThe long" || s6 !== sh.raw) { fails++; console.log("FAIL short retry:", JSON.stringify([sh.raw, s6])); }
// A retry that writes exactly the broken-off text again leaves it there once, however it is cut up and
// whatever whitespace it ends on; and the same on the stored side, which sees trimmed whole messages.
for (const pieces of [["The note says hello."], ["The note", " says hello.", "\n"], ["The note says hello.\n\n"]]) {
  const eq = new ReplyStreamFilter(); let shownEq = eq.push("First."); eq.segmentBreak();
  shownEq += eq.push("The note says hello."); eq.segmentBreak({ failed: true });
  for (const piece of pieces) shownEq += eq.push(piece);
  eq.segmentBreak(); shownEq += eq.finish(eq.raw);
  if (eq.raw !== "First.\n\nThe note says hello." || shownEq !== eq.raw) { fails++; console.log("FAIL an identical retry:", JSON.stringify(pieces), JSON.stringify(eq.raw), JSON.stringify(shownEq)); }
}
// A retry cut off at whitespace is still a retry: the next one carries on from the first broken-off text.
const tw = new ReplyStreamFilter(); let shownTw = tw.push("Hello world"); tw.segmentBreak({ failed: true });
shownTw += tw.push("Hello"); shownTw += tw.push("\n"); tw.segmentBreak({ failed: true });
shownTw += tw.push("Hello world. Done."); tw.segmentBreak(); shownTw += tw.finish(tw.raw);
if (tw.raw !== "Hello world. Done." || shownTw !== tw.raw || tw.diverged) { fails++; console.log("FAIL a retry cut off at whitespace:", JSON.stringify(tw.raw), JSON.stringify(shownTw)); }
// The same proposal block twice in one reply (a broken-off call and its reworded retry) is one proposal.
const twiceBlock = "```mindstone-calendar-proposal\n{\"operation\":\"create\",\"resource\":\"event\",\"data\":{\"title\":\"Review\"}}\n```";
const twiceText = "Booked it.\n\n" + twiceBlock + "\n\nAnything el\n\nDone, it is on the calendar.\n\n" + twiceBlock;
const once = { repeatedBlocksOnce: true };
const proposed = extractActionProposals(twiceText, once);
if (proposed.mutations.length !== 1) { fails++; console.log("FAIL a block repeated in a streamed reply is proposed", proposed.mutations.length, "times"); }
// Only a streamed turn's reply is read that way: anywhere else each block counts, as before.
for (const options of [undefined, {}, { repeatedBlocksOnce: false }]) {
  const each = extractActionProposals(twiceText, options);
  if (each.mutations.length !== 2) { fails++; console.log("FAIL a block repeated in a reply that was not streamed is proposed", each.mutations.length, "times with", JSON.stringify(options)); }
}
const twoBlocks = extractActionProposals(twiceBlock + "\n\n" + twiceBlock.replace("Review", "Planning"), once);
if (twoBlocks.mutations.length !== 2) { fails++; console.log("FAIL two different blocks are no longer two proposals:", twoBlocks.mutations.length); }
// The same block closed on its own line and closed after a blank line is the same block.
const spaced = extractActionProposals(twiceBlock + "\n\n" + twiceBlock.replace("}}\n```", "}}\n\n```"), once);
if (spaced.mutations.length !== 1) { fails++; console.log("FAIL a block repeated with other spacing at its end is proposed", spaced.mutations.length, "times"); }
// The same words under two kinds of block are two blocks: both are read.
const sameBody = "{\"path\":\"k.md\",\"content\":\"k\"}";
const kinds = extractActionProposals("```mindstone-memory-proposal\n" + sameBody + "\n```\n\n```mindstone-skill-proposal\n" + sameBody + "\n```", once);
if (!kinds.memory || !(kinds.skill || kinds.skillProposalError)) { fails++; console.log("FAIL the same words under two kinds of block were read as one block:", JSON.stringify(kinds).slice(0, 300)); }
// The stored reply is made by feeding whole messages through a filter: it must be the reply the live
// text gave, whatever the chunks and whichever parts broke off, and what was shown must be its start.
let replayFails = 0;
for (let n = 0; n < 3000; n++) {
  const messages = Array.from({ length: 1 + Math.floor(rnd() * 4) }, () => {
    const text = Array.from({ length: 1 + Math.floor(rnd() * 4) }, () => pick(pieces)).join(pick(["\n", "\n\n", " ", ""]));
    return { text, failed: rnd() < 0.35 };
  });
  // Some retries repeat the start of the part that broke off, as a model usually does.
  for (let i = 1; i < messages.length; i++) {
    if (!messages[i - 1].failed || rnd() >= 0.7) continue;
    const before = messages[i - 1].text.trim();
    // The whole text again, more after it, or only its start; with or without whitespace on the end.
    const again = rnd() < 0.3 ? before.slice(0, Math.floor(rnd() * (before.length + 1))) : before;
    messages[i].text = again + pick(["", "", " and more.", "\n\nThen this."]) + pick(["", "", "\n", " ", "\n\n"]);
  }
  const live = new ReplyStreamFilter(); let shown = "", ok = true;
  const whole = new ReplyStreamFilter();
  for (const message of messages) {
    for (let i = 0; i < message.text.length;) { const k = 1 + Math.floor(rnd() * 9); shown += live.push(message.text.slice(i, i + k)); i += k; }
    live.segmentBreak({ failed: message.failed });
    // What the executor stores: the message's own text as a part (assistantPartText), when it has any.
    if (assistantPartText(message.text)) { whole.push(assistantPartText(message.text)); whole.segmentBreak({ failed: message.failed }); }
  }
  const stored = extractActionProposals(whole.raw).text;
  if (live.raw !== whole.raw) ok = false;
  if (ok && !stored.startsWith(shown)) ok = false;
  if (ok) { shown += live.finish(stored); if (shown !== stored || live.diverged) ok = false; }
  if (!ok) { replayFails++; if (replayFails <= 3) console.log("FAIL live vs stored", JSON.stringify(messages), "\nlive raw:", JSON.stringify(live.raw), "\nwhole raw:", JSON.stringify(whole.raw), "\nshown:", JSON.stringify(shown)); }
}
fails += replayFails;
// If the stored reply turns out not to start with what was shown, the filter still shows its own text to the end.
const dv = new ReplyStreamFilter(); let s7 = dv.push("Hello `co"); s7 += dv.finish("Something else entirely");
if (s7 !== "Hello `co" || !dv.diverged) { fails++; console.log("FAIL a diverging stored reply cut the shown text off:", JSON.stringify(s7), dv.diverged); }
if (lagMax > 3) { fails++; console.log("FAIL plain prose is shown", lagMax, "characters late"); }
if (s3.length < code.length - 3) { fails++; console.log("FAIL an open code block is held back:", s3.length, "of", code.length); }
console.log("filter checks:", runs, "random replies,", fails, "failures");
process.exit(fails ? 1 : 0);
JS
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
# An identity for the default agent, so a reply reports its identity context (and, to the owner, where its files are).
agent = root / "mindstone" / "agents" / "default"
agent.mkdir(parents=True, exist_ok=True)
(agent / "IDENTITY.md").write_text("# Stream Smoke Agent\n\nAnswers as the stub says.\n")
(agent / "USER.md").write_text("# The owner\n\nOWNER-PROFILE-SENTINEL\n")
c.setdefault("agents", {}).setdefault("default", {}).update({"identityPath": "agents/default/IDENTITY.md", "userPath": "agents/default/USER.md"})
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider. A request whose messages hold no tool result is the first of a turn: it writes some
# text and calls the read tool. The request after the tool result writes the answer, with a proposal block
# in the middle, a few characters at a time.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_FLAGS="${STUB_FLAGS}" WORK="${WORK}" node -e '
const fs = require("fs");
const flag = (name) => fs.existsSync(process.env.STUB_FLAGS + "/" + name);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const PROPOSAL = "```mindstone-memory-proposal\n{\"path\":\"stream-smoke.md\",\"content\":\"PROPOSAL-BODY-NOT-SHOWN\"}\n```";
const ANSWER = "The note says hello.\n\n" + PROPOSAL + "\n\nThat is all of it, and `code` stays as written:\n\n```js\nconst kept = true;\n```";
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", async () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const afterTool = messages.some((m) => m.role === "tool");
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ stream: body.stream === true, afterTool, roles: messages.filter((m) => m.role === "user" || m.role === "assistant").map((m) => m.role), tools: messages.filter((m) => m.role === "tool").length }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    if (flag("always-500")) { res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-DOWN, sent Authorization: Bearer tokABC123def456GHI789" } })); return; }
    if (flag("fail-once") && !fs.existsSync(process.env.STUB_FLAGS + "/failed-once")) { fs.writeFileSync(process.env.STUB_FLAGS + "/failed-once", ""); res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-DOWN, sent Authorization: Bearer tokABC123def456GHI789" } })); return; }
    if (flag("empty-stop")) { res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "" }, null));
    const say = async (text, size, ms) => { for (let i = 0; i < text.length; i += size) { res.write(chunk({ content: text.slice(i, i + size) }, null)); await sleep(ms); } };
    // A call that ends normally with nothing a person could read: only whitespace, or only reasoning.
    if (flag("empty-space")) { res.write(chunk({ content: " \n  " }, null)); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    if (flag("empty-thinking")) { res.write(chunk({ reasoning_content: "THINKING-ONLY-SENTINEL, kept to itself." }, null)); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // A turn whose only output is a tool call: the first call is a read with no text, and the call after the tool result ends with nothing.
    if (flag("tool-then-empty") && !afterTool) { res.write(chunk({ tool_calls: [{ index: 0, id: "call_7", type: "function", function: { name: "read", arguments: JSON.stringify({ path: process.env.WORK + "/note.txt" }) } }] }, null)); res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return; }
    if (flag("tool-then-empty")) { res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // A call that says it ends on tool calls and carries none, and no text.
    if (flag("toolfinish-empty")) { res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return; }
    // A reply that is a proposal block and nothing else.
    if (flag("proposal-only")) { await say(PROPOSAL, 9, 5); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    if (flag("spaced")) {
      // Line breaks and spaces as deltas of their own, as some providers send them.
      for (const delta of ["Hello", ",", " world", ".", "\n\n", "Second", " ", "paragraph", ".", "\n\n", "1", ".", " first", "\n", "2", ".", " second"]) { res.write(chunk({ content: delta }, null)); await sleep(10); }
      res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return;
    }
    if (flag("twice")) {
      // The same calendar block twice in one reply.
      const block = "```mindstone-calendar-proposal\n{\"operation\":\"create\",\"resource\":\"event\",\"data\":{\"summary\":\"Review\"}}\n```";
      await say("Booked it.\n\n" + block + "\n\nAnd once more.\n\n" + block, 9, 5); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return;
    }
    if (flag("plain")) { await say("  One plain answer, no tools.  ", 4, 25); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // A proposal block written slowly: the gateway holds it back for well over a second (#416).
    if (flag("slow-block")) { await say("Here it is:\n\n```mindstone-memory-proposal\n{\"path\":\"held.md\",\"content\":\"" + "HELD-BODY ".repeat(30) + "\"}\n```\n\nDone.", 6, 30); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // Two blocks, each stopped mid-way for 1.5 s, with text between: two holds, so two statuses (#416).
    if (flag("two-holds")) { await say("First:\n\n```mindstone-memory-proposal\n{\"path\":\"one.md\",", 8, 10); await sleep(1500); await say("\"content\":\"ONE-BODY\"}\n```\n\nThen the second:\n\n```mindstone-memory-proposal\n{\"path\":\"two.md\",", 32, 10); await sleep(1500); await say("\"content\":\"TWO-BODY\"}\n```\n\nDone.", 64, 5); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // A proposal block the model stops writing for two seconds mid-way: the hold is said while nothing arrives (#416).
    if (flag("silent-block")) { await say("Here it is:\n\n```mindstone-memory-proposal\n{\"path\":\"held.md\",", 8, 10); await sleep(2000); await say("\"content\":\"SILENT-BODY\"}\n```\n\nDone.", 64, 5); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    // A call of a tool that is no tool of the turn, under a name with characters no tool name has.
    if (flag("bad-tool") && !afterTool) { res.write(chunk({ tool_calls: [{ index: 0, id: "call_9", type: "function", function: { name: "no such/tool <x>", arguments: "{}" } }] }, null)); res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return; }
    if (flag("bad-tool")) { await say("That tool is not there.", 6, 10); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    if (!afterTool) {
      await say("Let me read the note first.\n", 5, 40);
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: process.env.WORK + "/note.txt" }) } }] }, null));
      res.write(chunk({}, "tool_calls"));
      res.end("data: [DONE]\n\n");
      return;
    }
    if (flag("break-after-tool")) { await say("Half an ans", 4, 40); res.destroy(); return; }
    if (flag("reword") && !fs.existsSync(process.env.STUB_FLAGS + "/reworded")) { fs.writeFileSync(process.env.STUB_FLAGS + "/reworded", ""); await say("Old start of the answer that", 5, 30); res.destroy(); return; }
    if (flag("reword")) { await say("A completely different answer.\n`last` line", 5, 30); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); return; }
    if (flag("break-once") && !fs.existsSync(process.env.STUB_FLAGS + "/broke")) { fs.writeFileSync(process.env.STUB_FLAGS + "/broke", ""); await say("The note says he", 4, 40); res.destroy(); return; }
    await say(ANSWER, 6, 30);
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

# stream NAME CONVERSATION TEXT: a streamed turn; each content chunk is written to ${OUT}/NAME.json with when it arrived.
stream() {
  URL="${URL}" node --input-type=module -e '
import fs from "node:fs";
const [name, conversation, text] = process.argv.slice(1);
const started = Date.now();
const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-" + (process.env.STREAM_ROLE || "admin"), "x-mindstone-user-role": process.env.STREAM_ROLE || "admin", "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages: [{ role: "user", content: text }] }), signal: AbortSignal.timeout(90000) });
const chunks = []; const notes = []; const statuses = []; let buffer = "", done = false, finish = null; const decoder = new TextDecoder();
for await (const part of response.body) {
  buffer += decoder.decode(part, { stream: true });
  let at;
  while ((at = buffer.indexOf("\n\n")) >= 0) {
    const data = buffer.slice(0, at).replace(/^data: /, ""); buffer = buffer.slice(at + 2);
    if (data === "[DONE]") { done = true; continue; }
    const parsed = JSON.parse(data); const choice = parsed.choices[0];
    if (choice.finish_reason) finish = choice.finish_reason;
    if (choice.delta.content) chunks.push({ at: Date.now() - started, text: choice.delta.content });
    // A line about a tool in use comes beside the reply, as reasoning: kept with how much of the reply had arrived by then.
    if (choice.delta.reasoning_content) notes.push({ at: Date.now() - started, text: choice.delta.reasoning_content, after: chunks.map((c) => c.text).join("") });
    // A status about the reply (#416: "reply_held"), on the same chunk as its note.
    if (parsed.mindstone?.status) statuses.push({ at: Date.now() - started, status: parsed.mindstone.status, text: choice.delta.reasoning_content ?? "", after: chunks.map((c) => c.text).join("") });
  }
}
fs.writeFileSync(name, JSON.stringify({ status: response.status, type: response.headers.get("content-type"), chunks, notes, statuses, text: chunks.map((c) => c.text).join(""), done, finish, ms: Date.now() - started }));' "${OUT}/$1.json" "$2" "$3"
}
check() { node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const bad = []; new Function("r", "bad", process.argv[2])(r, bad); if (bad.length) { console.error(bad.join("; ") + "\n" + JSON.stringify({ ...r, chunks: r.chunks.length }).slice(0, 1500)); process.exit(1); }' "${OUT}/$1.json" "$2"; }

# The turn puts a memory write up for approval, so the gateway ends the reply with its own line: where
# to approve it, as a link the Console opens. It is there whatever the model wrote.
APPROVALS_NOTE='(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)'
# The block is cut out cleanly, with its lines and the line break that ends them (#416 PM rule (b)).
EXPECTED="$(node -e 'process.stdout.write("Let me read the note first.\n\nThe note says hello.\n\n\nThat is all of it, and `code` stays as written:\n\n```js\nconst kept = true;\n```\n\n" + process.argv[1])' "${APPROVALS_NOTE}")"

# A turn with text, a tool call, and an answer that carries a proposal block.
stream tool conv-stream-1 "What does the note say?"
EXPECTED="${EXPECTED}" check tool '
if (r.status !== 200 || !/text\/event-stream/.test(r.type)) bad.push("not a 200 event stream");
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
if (r.text !== process.env.EXPECTED) bad.push("the streamed text is not the reply with its parts an empty line apart and the proposal block out");
if (r.text.includes("mindstone-memory-proposal") || r.text.includes("PROPOSAL-BODY")) bad.push("a proposal block was shown");
if (r.chunks.length < 15) bad.push("only " + r.chunks.length + " content chunks");
const first = r.chunks[0]?.at ?? 0, last = r.chunks.at(-1)?.at ?? 0;
if (last - first < 700) bad.push("the text arrived within " + (last - first) + " ms: not as it was written");
let seen = "", preToolAt;
for (const c of r.chunks) { seen += c.text; if (preToolAt === undefined && seen.includes("Let me read the note first.")) preToolAt = c.at; }
if (preToolAt === undefined || r.ms - preToolAt < 500) bad.push("text before the tool call was not shown well before the answer was finished");
' || fail "a streamed turn with a tool call"
grep -q '"afterTool":true' "${STUB_LOG}" || fail "the stub never saw the tool result: the tool call did not run"
# The tool the agent used is named beside the reply, once, after the text written before the call and
# before the answer; it is no part of the reply's text (checked above) nor of what is stored (below).
check tool '
if (r.notes.length !== 1 || r.notes[0].text !== "Calling read\n") bad.push("the tool in use was not named once beside the reply: " + JSON.stringify(r.notes));
else if (!r.notes[0].after.includes("Let me read the note first.") || r.notes[0].after.includes("The note says")) bad.push("the tool was named at the wrong point of the reply: after " + JSON.stringify(r.notes[0].after));
if (r.text.includes("Calling read")) bad.push("the line about the tool is in the reply text");
if (r.statuses.length) bad.push("a reply with nothing held got a status: " + JSON.stringify(r.statuses));
' || fail "the tool in use is named beside the reply"

# What was shown is what is stored.
# stored [TEXT]: the last stored assistant reply that carries TEXT (the note answer by default).
stored() {
  CARRIES="${1:-The note says hello}" \
  node --input-type=module -e '
import fs from "node:fs";
import path from "node:path";
const dir = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } }; walk(dir);
const texts = [];
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) { if (!line.trim()) continue; try { const e = JSON.parse(line); if (e.role === "assistant" && typeof e.text === "string" && e.text.includes(process.env.CARRIES)) texts.push(e.text); } catch {} }
process.stdout.write(texts.at(-1) ?? "");'
}
STORED="$(stored)"
[[ "${STORED}" == "${EXPECTED}" ]] || fail "the stored reply is not what was streamed: $(printf '%s' "${STORED}" | head -c 400)"

# A turn that uses no tool names none.
# A plain answer: leading and trailing whitespace is not shown, and it still arrives in pieces.
touch "${STUB_FLAGS}/plain"
stream plain conv-stream-2 "Say something plain."
check plain '
if (r.text !== "One plain answer, no tools.") bad.push("the plain reply is " + JSON.stringify(r.text));
if (r.notes.length) bad.push("a turn that called no tool named one: " + JSON.stringify(r.notes));
if (r.statuses.length) bad.push("a reply with nothing held got a status: " + JSON.stringify(r.statuses));
if (r.chunks.length < 4) bad.push("only " + r.chunks.length + " chunks");
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a plain streamed turn"


# Line breaks and spaces that arrive as deltas of their own are part of the text.
touch "${STUB_FLAGS}/spaced"
stream spaced conv-stream-6 "Say it in pieces."
check spaced '
const want = "Hello, world.\n\nSecond paragraph.\n\n1. first\n2. second";
if (r.text !== want) bad.push("deltas that are only whitespace were dropped: " + JSON.stringify(r.text));
' || fail "a reply whose line breaks arrive as their own deltas"
[[ "$(stored 'Second paragraph')" == "$(printf 'Hello, world.\n\nSecond paragraph.\n\n1. first\n2. second')" ]] || fail "the stored reply with its line breaks is not what was streamed"
rm "${STUB_FLAGS}/spaced"

# Without stream: JSON, and the reply is the last message only, as before.
curl -s --max-time 60 -o "${OUT}/json" -H 'Content-Type: application/json' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: conv-stream-3' \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"plain json"}]}' "${URL}/v1/chat/completions"
grep -q '"object": \?"chat.completion"' "${OUT}/json" || { cat "${OUT}/json"; fail "a request without stream was not answered as JSON"; }
grep -q 'One plain answer, no tools.' "${OUT}/json" || { cat "${OUT}/json"; fail "the JSON answer has no reply"; }
# A reply that put nothing up for approval does not get the approvals line.
if grep -q 'mindstone/approvals' "${OUT}/json"; then fail "a reply with no proposal was given the approvals line"; fi
rm "${STUB_FLAGS}/plain"

# A hold of over a second (a proposal block written slowly) is said once, as a "reply_held" status beside
# the reply (#416): the chunk carries reasoning_content "Writing a proposal for your approval…\n" (proposal
# text is held; any other hold says "Still writing…\n") and "mindstone": {"status": "reply_held"}.
touch "${STUB_FLAGS}/slow-block"
stream held conv-stream-held "Save something slowly."
check held '
if (r.statuses.length !== 1 || r.statuses[0].status !== "reply_held" || r.statuses[0].text !== "Writing a proposal for your approval\u2026\n") bad.push("no single reply_held status: " + JSON.stringify(r.statuses));
else if (r.statuses[0].after !== "Here it is:") bad.push("the status came at the wrong place: " + JSON.stringify(r.statuses[0]));
if (r.text.includes("HELD-BODY") || r.text.includes("mindstone-memory-proposal")) bad.push("the held block was shown");
if (!r.text.startsWith("Here it is:") || !r.text.includes("Done.")) bad.push("the reply is " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a held proposal block is said as a reply_held status"
rm "${STUB_FLAGS}/slow-block"
# The model goes quiet for two seconds in the middle of a block: the status still comes about a second into
# the hold, while nothing arrives, not with the next delta.
touch "${STUB_FLAGS}/silent-block"
stream silent conv-stream-silent "Save something, then pause."
check silent '
const last = r.chunks[r.chunks.length - 1];
if (r.statuses.length !== 1 || r.statuses[0].status !== "reply_held") bad.push("no single reply_held status: " + JSON.stringify(r.statuses));
else if (r.statuses[0].after !== "Here it is:") bad.push("the status came at the wrong place: " + JSON.stringify(r.statuses[0]));
else if (!last || last.at - r.statuses[0].at < 600) bad.push("the status came with the next delta from the model, not during the silence: status at " + r.statuses[0].at + " ms, last chunk at " + (last && last.at) + " ms");
if (r.text.includes("SILENT-BODY") || !r.text.includes("Done.")) bad.push("the reply is " + JSON.stringify(r.text));
' || fail "a hold is said while the model writes nothing (a timer, not the next delta)"
rm "${STUB_FLAGS}/silent-block"
# Two holds of over a second, with text that streams between them: one status for each (once per hold).
touch "${STUB_FLAGS}/two-holds"
stream twoholds conv-stream-twoholds "Save two things, slowly."
check twoholds '
if (r.statuses.length !== 2 || r.statuses.some((status) => status.status !== "reply_held")) bad.push("not one status per hold: " + JSON.stringify(r.statuses));
else if (r.statuses[0].after !== "First:" || !r.statuses[1].after.includes("Then the second:")) bad.push("the statuses came at the wrong places: " + JSON.stringify(r.statuses));
if (r.text.includes("ONE-BODY") || r.text.includes("TWO-BODY") || !r.text.includes("Done.")) bad.push("the reply is " + JSON.stringify(r.text));
' || fail "each hold of over a second is said once (two holds, two statuses)"
rm "${STUB_FLAGS}/two-holds"

# A call of a tool the turn does not have, under a name no tool could have: the line carries the name
# cut down to a tool name's characters, then says the call returned an error; neither is in the reply.
touch "${STUB_FLAGS}/bad-tool"
stream badtool conv-stream-badtool "Use a tool that is not there."
check badtool '
if (JSON.stringify(r.notes.map((n) => n.text)) !== JSON.stringify(["Calling nosuchtoolx\n", "nosuchtoolx returned an error\n"])) bad.push("a call of a tool that is not there was named as " + JSON.stringify(r.notes.map((n) => n.text)));
if (r.notes.some((n) => n.after !== "")) bad.push("the lines about the call did not come before the reply");
if (r.text !== "That tool is not there.") bad.push("the reply is " + JSON.stringify(r.text));
' || fail "a call of a tool that is not there"
rm "${STUB_FLAGS}/bad-tool"

# A block written twice in one reply: one proposal when the turn was streamed (its reply holds a broken-off
# call's text and its retry's), two when it was not, as before.
proposals() { { grep -rho '"approval_proposed"' "${TEMP_RUNTIME}/mindstone" 2>/dev/null || true; } | wc -l | tr -d ' '; }
touch "${STUB_FLAGS}/twice"
BEFORE="$(proposals)"
stream twice conv-stream-twice "Book the review."
NOTE="${APPROVALS_NOTE}" check twice 'if (r.text !== "Booked it.\n\n\nAnd once more.\n\n" + process.env.NOTE) bad.push("the reply with two blocks was shown as " + JSON.stringify(r.text));' || fail "a streamed reply with the same block twice"
STREAMED="$(( $(proposals) - BEFORE ))"
curl -s --max-time 60 -o "${OUT}/twice-json" -H 'Content-Type: application/json' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: conv-plain-twice' \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Book the review."}]}' "${URL}/v1/chat/completions"
PLAIN="$(( $(proposals) - BEFORE - STREAMED ))"
rm "${STUB_FLAGS}/twice"
# Without stream too, and once however many proposals the turn made.
NOTE="${APPROVALS_NOTE}" node -e '
const body = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const text = body.choices[0].message.content;
if (text !== "Booked it.\n\n\nAnd once more.\n\n" + process.env.NOTE) { console.error("the reply without stream is " + JSON.stringify(text)); process.exit(1); }
' "${OUT}/twice-json" || fail "a reply without stream that put something up for approval does not end with the approvals line, once"
[[ "${STREAMED}" -ge 1 && "${PLAIN}" == "$(( STREAMED * 2 ))" ]] || fail "the same block twice: ${STREAMED} proposal record(s) for the streamed turn, ${PLAIN} for the one without stream (twice as many expected)"

# The model call breaks after the tool call, part way through the answer: what was shown stays, and a line says it stopped.
touch "${STUB_FLAGS}/break-after-tool"
stream broken conv-stream-4 "What does the note say?"
check broken '
if (r.status !== 200) bad.push("status " + r.status);
if (!/^Let me read the note first\.\n\nHalf an ans\n\n\[The reply stopped here[^\]]*\]$/.test(r.text)) bad.push("not the text shown before the failure, once, then a line saying the reply stopped");
if (!r.done || r.finish !== "stop") bad.push("the stream did not end with a stop chunk and [DONE]");
' || fail "a turn that fails after text was shown"
[[ "$(stored 'Half an ans')" == "$(printf 'Let me read the note first.\n\nHalf an ans')" ]] || fail "after a failure part way the stored reply is not the text that was shown (without the line saying it stopped): $(stored 'Half an ans' | head -c 300)"
rm "${STUB_FLAGS}/break-after-tool"

# The model call breaks off and its retry says something else: the broken-off text stays, the new
# answer follows it whole, and that is what is stored.
touch "${STUB_FLAGS}/reword"
stream reworded conv-stream-7 "What does the note say?"
REWORDED="$(printf 'Let me read the note first.\n\nOld start of the answer that\n\nA completely different answer.\n`last` line')"
REWORDED="${REWORDED}" check reworded '
if (r.text !== process.env.REWORDED) bad.push("a retry that says something else did not leave both texts, to the end: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a model call whose retry says something else"
[[ "$(stored 'A completely different answer')" == "${REWORDED}" ]] || fail "after a reworded retry the stored reply is not what was streamed: $(stored 'A completely different answer' | head -c 300)"
rm "${STUB_FLAGS}/reword"

# The provider fails every time, before any text: the stream says the model did not answer (#147), to
# the owner with what the provider said (credentials masked), to a regular user without it.
touch "${STUB_FLAGS}/always-500"
stream down conv-stream-8 "Anyone there?"
check down '
if (!/^\[The model did not answer: the model call failed: [^\]]*PROVIDER-DOWN[^\]]*\]$/.test(r.text)) bad.push("the owner was not told the model did not answer, with what the provider said: " + JSON.stringify(r.text));
if (r.text.includes("tokABC123def456GHI789")) bad.push("a credential in the provider error reached the client");
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a provider that fails before any text"
STREAM_ROLE=user stream down-user conv-stream-8u "Anyone there?"
check down-user '
if (r.text !== "[The model did not answer: its provider returned an error]") bad.push("a regular user was not told just that the model did not answer: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a provider that fails before any text, for a regular user"
# The same without stream is an error status, not a 200 with an empty reply (#147): the owner is told
# what the provider said, a regular user only that it failed. The same on /v1/responses.
plain_fail() { curl -s -o "${TEMP_RUNTIME}/fail-$1${2:+-resp}.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-mindstone-user-role: $1" -H "x-mindstone-user-id: smoke-$1" -H "x-mindstone-conversation-id: conv-fail-$1${2:+-resp}" -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Anyone there, plainly?"}],"input":"Anyone there, plainly?"}' "${URL}${2:-/v1/chat/completions}"; }
[[ "$(plain_fail admin)" == "500" ]] || fail "a turn whose model never answered was answered $(cat "${TEMP_RUNTIME}/fail-admin.json" | head -c 300), not with an error status"
grep -q 'the model call failed' "${TEMP_RUNTIME}/fail-admin.json" && grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/fail-admin.json" || fail "the owner was not told what the provider said: $(head -c 300 "${TEMP_RUNTIME}/fail-admin.json")"
[[ "$(plain_fail user)" == "500" ]] || fail "a regular user's turn whose model never answered was not answered with an error status"
grep -q 'the model did not answer' "${TEMP_RUNTIME}/fail-user.json" || fail "a regular user was not told the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/fail-user.json")"
if grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/fail-user.json"; then fail "a regular user was sent the provider error text"; fi
[[ "$(plain_fail admin /v1/responses)" == "500" ]] || fail "/v1/responses: a turn whose model never answered was not an error status: $(head -c 300 "${TEMP_RUNTIME}/fail-admin-resp.json")"
grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/fail-admin-resp.json" || fail "/v1/responses: the owner was not told what the provider said: $(head -c 300 "${TEMP_RUNTIME}/fail-admin-resp.json")"
[[ "$(plain_fail user /v1/responses)" == "500" ]] || fail "/v1/responses: a regular user's failed turn was not an error status"
grep -q 'the model did not answer' "${TEMP_RUNTIME}/fail-user-resp.json" || fail "/v1/responses: a regular user was not told the model did not answer"
if grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/fail-user-resp.json"; then fail "/v1/responses: a regular user was sent the provider error text"; fi
# A tenant-scoped run is told that it failed, never what the provider said, and gets no transcript entry of the failure.
[[ "$(curl -s -o "${TEMP_RUNTIME}/fail-tenant.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d '{"input":"Anyone there?","tenantId":"acme","userId":"u1"}' "${URL}/agents/default/runs")" == "500" ]] || fail "a tenant run whose model never answered was not an error status: $(head -c 300 "${TEMP_RUNTIME}/fail-tenant.json")"
grep -q 'the model did not answer' "${TEMP_RUNTIME}/fail-tenant.json" || fail "a tenant run was not told the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/fail-tenant.json")"
if grep -q 'PROVIDER-DOWN\|"entry"' "${TEMP_RUNTIME}/fail-tenant.json"; then fail "a tenant run was sent the provider error text or the failure entry: $(head -c 400 "${TEMP_RUNTIME}/fail-tenant.json")"; fi
# An owner-scoped run of the same route is told (control: the route itself still says what failed).
curl -s -o "${TEMP_RUNTIME}/fail-ownerrun.json" -X POST -H 'content-type: application/json' -d '{"input":"Anyone there?"}' "${URL}/agents/default/runs"
grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/fail-ownerrun.json" || fail "an owner run was not told what the provider said: $(head -c 300 "${TEMP_RUNTIME}/fail-ownerrun.json")"
# The credential in the provider's error is masked wherever it went: every answer, every transcript, the gateway log.
if grep -rq 'tokABC123def456GHI789' "${TEMP_RUNTIME}"/fail-*.json "${TEMP_RUNTIME}/gateway.log" $(find "${TEMP_RUNTIME}" -name '*.jsonl' -newer "${STUB_FLAGS}/always-500" -exec grep -l 'routing_failed' {} +); then fail "a credential from the provider error was sent, stored as a failure, or logged"; fi
grep -q 'Bearer \*\*\*' "${TEMP_RUNTIME}/fail-admin.json" || fail "control: the owner's answer does not show the masked credential: $(head -c 400 "${TEMP_RUNTIME}/fail-admin.json")"
grep -q '\[route\] run .* failed' "${TEMP_RUNTIME}/gateway.log" || fail "the gateway log has no line for the failed model call"
# Nothing is stored as a reply for any of them: the transcripts hold the failure as an event, and no empty assistant entry.
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME);
let failed = 0; const empty = [];
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  if (typeof e.sessionKey !== "string" || !/conv-stream-8|conv-fail-/.test(e.sessionKey)) continue;
  if (e.role === "assistant" && !String(e.text ?? "").trim()) empty.push(e.sessionKey);
  if (e.role === "event" && e.metadata && e.metadata.event === "routing_failed" && /the model call failed/.test(String(e.text))) failed += 1;
}
if (empty.length) { console.error("an empty assistant reply was stored for " + empty.join(", ")); process.exit(1); }
if (failed !== 6) { console.error(failed + " of the 6 failed chat turns are recorded as failures"); process.exit(1); }
' || fail "a turn whose model never answered is stored as a failure"
rm "${STUB_FLAGS}/always-500"
# A model that finishes and writes nothing gave no answer either (#260): the same failed turn, with its
# own words for the owner ("the model returned no text") and the same generic line for anyone else.
# Nothing: no content at all (empty-stop), only whitespace (empty-space), only reasoning (empty-thinking).
NO_TEXT='the model returned no text'
# empty_plain ROLE NAME [PATH]: a turn without stream, in the conversation conv-empty-NAME.
empty_plain() { curl -s -o "${TEMP_RUNTIME}/empty-$2.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-mindstone-user-role: $1" -H "x-mindstone-user-id: smoke-$1" -H "x-mindstone-conversation-id: conv-empty-$2" -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Say nothing."}],"input":"Say nothing."}' "${URL}${3:-/v1/chat/completions}"; }
# error_message FILE: the message of an OpenAI-style error body.
error_message() { node -e 'let b = {}; try { b = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); } catch {} process.stdout.write(String((b.error && b.error.message) ?? b.error ?? ""));' "${TEMP_RUNTIME}/$1.json"; }
for kind in stop space thinking; do
  touch "${STUB_FLAGS}/empty-${kind}"
  [[ "$(empty_plain admin "${kind}-admin")" == "500" ]] || fail "a model that finished with no text (${kind}) was answered $(head -c 300 "${TEMP_RUNTIME}/empty-${kind}-admin.json"), not with an error status"
  [[ "$(error_message "empty-${kind}-admin")" == "${NO_TEXT}" ]] || fail "the owner was not told the model returned no text (${kind}): $(head -c 300 "${TEMP_RUNTIME}/empty-${kind}-admin.json")"
  stream "empty-${kind}" "conv-empty-${kind}-stream" "Say nothing."
  check "empty-${kind}" '
if (r.status !== 200 || !/text\/event-stream/.test(r.type)) bad.push("not a 200 event stream: " + r.status + " " + r.type);
if (r.text !== "[The model did not answer: the model returned no text]") bad.push("the owner was not told the model returned no text: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a streamed turn whose model finished with no text (${kind})"
  rm "${STUB_FLAGS}/empty-${kind}"
done
# Control: the reasoning the stub sent was read as the model's thinking, so that case was a call with thinking and no text.
grep -rq 'THINKING-ONLY-SENTINEL' "${TEMP_RUNTIME}" --include='*.jsonl' || fail "control: the stub's reasoning is in no session file, so the reasoning-only case was a plain empty call"
if grep -q 'THINKING-ONLY-SENTINEL' "${OUT}/empty-thinking.json" "${TEMP_RUNTIME}/empty-thinking-admin.json"; then fail "the model's reasoning was sent as the reply"; fi
touch "${STUB_FLAGS}/empty-stop"
# A regular user is told only that the model did not answer; so is a scoped run. The same on /v1/responses.
[[ "$(empty_plain user stop-user)" == "500" ]] || fail "a regular user's turn whose model returned no text was not an error status"
[[ "$(error_message empty-stop-user)" == "the model did not answer: its provider returned an error" ]] || fail "a regular user was not told just that the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/empty-stop-user.json")"
[[ "$(empty_plain admin stop-admin-resp /v1/responses)" == "500" ]] || fail "/v1/responses: a model that returned no text was not an error status: $(head -c 300 "${TEMP_RUNTIME}/empty-stop-admin-resp.json")"
[[ "$(error_message empty-stop-admin-resp)" == "${NO_TEXT}" ]] || fail "/v1/responses: the owner was not told the model returned no text: $(head -c 300 "${TEMP_RUNTIME}/empty-stop-admin-resp.json")"
[[ "$(empty_plain user stop-user-resp /v1/responses)" == "500" ]] || fail "/v1/responses: a regular user's turn whose model returned no text was not an error status"
[[ "$(error_message empty-stop-user-resp)" == "the model did not answer: its provider returned an error" ]] || fail "/v1/responses: a regular user was not told just that the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/empty-stop-user-resp.json")"
STREAM_ROLE=user stream empty-stop-user conv-empty-stop-stream-user "Say nothing."
check empty-stop-user '
if (r.text !== "[The model did not answer: its provider returned an error]") bad.push("a regular user was not told just that the model did not answer: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a streamed turn whose model finished with no text, for a regular user"
[[ "$(curl -s -o "${TEMP_RUNTIME}/empty-tenant.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d '{"input":"Say nothing.","tenantId":"acme","userId":"u3"}' "${URL}/agents/default/runs")" == "500" ]] || fail "a tenant run whose model returned no text was not an error status: $(head -c 300 "${TEMP_RUNTIME}/empty-tenant.json")"
[[ "$(error_message empty-tenant)" == "the model did not answer: its provider returned an error" ]] || fail "a tenant run was not told just that the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/empty-tenant.json")"
if grep -q "${NO_TEXT}"'\|"entry"' "${TEMP_RUNTIME}/empty-tenant.json"; then fail "a tenant run was sent the failure's own text or its entry: $(head -c 400 "${TEMP_RUNTIME}/empty-tenant.json")"; fi
curl -s -o "${TEMP_RUNTIME}/empty-ownerrun.json" -X POST -H 'content-type: application/json' -d '{"input":"Say nothing."}' "${URL}/agents/default/runs"
[[ "$(error_message empty-ownerrun)" == "${NO_TEXT}" ]] || fail "an owner run was not told the model returned no text: $(head -c 300 "${TEMP_RUNTIME}/empty-ownerrun.json")"
rm "${STUB_FLAGS}/empty-stop"
# Nothing is stored as a reply for any of them: each chat turn is a failure event, and there is no assistant entry at all.
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME);
let failed = 0; const replies = [];
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  if (typeof e.sessionKey !== "string" || !/conv-empty-/.test(e.sessionKey)) continue;
  if (e.role === "assistant") replies.push(e.sessionKey);
  if (e.role === "event" && e.metadata && e.metadata.event === "routing_failed" && e.text === "the model returned no text") failed += 1;
}
if (replies.length) { console.error("an assistant reply was stored for " + replies.join(", ")); process.exit(1); }
if (failed !== 10) { console.error(failed + " of the 10 chat turns whose model returned no text are recorded as failures"); process.exit(1); }
' || fail "a turn whose model returned no text is stored as a failure"
# One more turn whose model wrote nothing, this one a call that ends on tool calls with none, so its failure carries a
# stop reason (toolUse). The route log line leaves the stop reason out (#642): a pi-messages backend's own event sets
# it, unchecked. The count below is anchored at the line's end, so a stop reason after the phrase fails it.
touch "${STUB_FLAGS}/toolfinish-empty"
[[ "$(empty_plain admin toolfinish-admin)" == "500" ]] || fail "a model that ended on tool calls with none and no text was answered $(head -c 300 "${TEMP_RUNTIME}/empty-toolfinish-admin.json"), not with an error status"
[[ "$(error_message empty-toolfinish-admin)" == "${NO_TEXT} (stop reason: toolUse)" ]] || fail "control: the failure of a call that ended on tool calls with none does not carry its stop reason: $(head -c 300 "${TEMP_RUNTIME}/empty-toolfinish-admin.json")"
rm "${STUB_FLAGS}/toolfinish-empty"
[[ "$(grep -c "\[route\] run .* failed .*: ${NO_TEXT}\$" "${TEMP_RUNTIME}/gateway.log")" == "13" ]] || fail "the gateway log does not have a line ending in the no-text phrase for each of the 13 turns whose model returned no text"
# The conversation goes on: its next message is answered, with the unanswered question still in what
# the model is sent, once, and no reply of the model's between the two.
touch "${STUB_FLAGS}/plain"
# reply_content NAME: the reply's text in ${TEMP_RUNTIME}/after-NAME.json.
reply_content() { node -e 'let b = {}; try { b = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); } catch {} process.stdout.write(String(b.choices?.[0]?.message?.content ?? ""));' "${TEMP_RUNTIME}/after-$1.json"; }
after_empty() { curl -s -o "${TEMP_RUNTIME}/after-$1.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: conv-empty-$2" -d "$3" "${URL}/v1/chat/completions"; }
[[ "$(after_empty next stop-admin '{"model":"mindstone/default","messages":[{"role":"user","content":"Say nothing."},{"role":"user","content":"And now?"}]}')" == "200" ]] || fail "the message after a turn whose model returned no text was not answered: $(head -c 300 "${TEMP_RUNTIME}/after-next.json")"
[[ "$(reply_content next)" == "One plain answer, no tools." ]] || fail "the message after a turn whose model returned no text did not get the model's answer: $(head -c 300 "${TEMP_RUNTIME}/after-next.json")"
[[ "$(tail -n 1 "${STUB_LOG}")" == *'"roles":["user","user"]'* ]] || fail "after a turn whose model returned no text the model was sent $(tail -n 1 "${STUB_LOG}")"
# Regenerate: the same question again is answered, and the unanswered turn is taken back, so the model is sent the question once.
TAKEN_BACK="$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log" || true)"
[[ "$(after_empty regen space-admin '{"model":"mindstone/default","messages":[{"role":"user","content":"Say nothing."}]}')" == "200" ]] || fail "a regenerate after a turn whose model returned no text was not answered: $(head -c 300 "${TEMP_RUNTIME}/after-regen.json")"
[[ "$(reply_content regen)" == "One plain answer, no tools." ]] || fail "a regenerate after a turn whose model returned no text did not get the model's answer"
[[ "$(tail -n 1 "${STUB_LOG}")" == *'"roles":["user"]'* ]] || fail "a regenerate after a turn whose model returned no text sent the model $(tail -n 1 "${STUB_LOG}")"
[[ "$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log" || true)" == "$((TAKEN_BACK + 1))" ]] || fail "a regenerate after a turn whose model returned no text did not take the unanswered turn back"
rm "${STUB_FLAGS}/plain"
# A reply that is only a proposal block is not an empty reply: it is the gateway's Approvals line, streamed or not.
touch "${STUB_FLAGS}/proposal-only"
[[ "$(after_empty proposal proposal '{"model":"mindstone/default","messages":[{"role":"user","content":"Remember this."}]}')" == "200" ]] || fail "a reply that is only a proposal block was not answered: $(head -c 300 "${TEMP_RUNTIME}/after-proposal.json")"
[[ "$(reply_content proposal)" == "${APPROVALS_NOTE}" ]] || fail "a reply that is only a proposal block is not the Approvals line: $(head -c 300 "${TEMP_RUNTIME}/after-proposal.json")"
stream proposal-only conv-empty-proposal-stream "Remember this."
APPROVALS_NOTE="${APPROVALS_NOTE}" check proposal-only '
if (r.text !== process.env.APPROVALS_NOTE) bad.push("a streamed reply that is only a proposal block is not the Approvals line: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a streamed reply that is only a proposal block"
rm "${STUB_FLAGS}/proposal-only"
# A turn whose only output is a tool call is not a failed turn (#260): the model calls read with no text,
# the tool runs, and the call after the tool result ends with nothing. That turn is an empty reply, as
# before: 200, streamed or not, for the owner and for a regular user, with no failure event.
# toolonly NAME ROLE MESSAGES: a turn without stream in the conversation conv-toolonly-NAME.
toolonly() { curl -s -o "${TEMP_RUNTIME}/after-toolonly-$1.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-mindstone-user-role: $2" -H "x-mindstone-user-id: smoke-$2" -H "x-mindstone-conversation-id: conv-toolonly-$1" -d "{\"model\":\"mindstone/default\",\"messages\":$3}" "${URL}/v1/chat/completions"; }
touch "${STUB_FLAGS}/tool-then-empty"
CALLS_BEFORE="$(wc -l <"${STUB_LOG}" | tr -d ' ')"
[[ "$(toolonly admin admin '[{"role":"user","content":"Read the note."}]')" == "200" ]] || fail "a turn whose only output is a tool call was not answered 200: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-admin.json")"
[[ "$(reply_content toolonly-admin)" == "" ]] || fail "a turn whose only output is a tool call was not the empty reply it was before: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-admin.json")"
# Control: the tool ran, in two model calls (the read, then the call after its result).
[[ "$(tail -n +"$((CALLS_BEFORE + 1))" "${STUB_LOG}" | grep -c '"afterTool":false')" == "1" && "$(tail -n +"$((CALLS_BEFORE + 1))" "${STUB_LOG}" | grep -c '"afterTool":true')" == "1" ]] || fail "control: the tool-only turn was not one read and one call after it: $(tail -n +"$((CALLS_BEFORE + 1))" "${STUB_LOG}")"
[[ "$(toolonly user user '[{"role":"user","content":"Read the note."}]')" == "200" ]] || fail "a regular user's turn whose only output is a tool call was not answered 200: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-user.json")"
stream toolonly-stream conv-toolonly-stream "Read the note."
check toolonly-stream '
if (r.status !== 200 || !/text\/event-stream/.test(r.type)) bad.push("not a 200 event stream: " + r.status + " " + r.type);
if (r.text.includes("did not answer") || r.text.includes("stopped here")) bad.push("a turn whose only output is a tool call was told it failed: " + JSON.stringify(r.text));
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
if (JSON.stringify(r.notes.map((n) => n.text)) !== JSON.stringify(["Calling read\n"])) bad.push("control: the read was not named beside the reply: " + JSON.stringify(r.notes));
' || fail "a streamed turn whose only output is a tool call"
# The next message carries on from that turn: the tool result is in what the model is sent, once, the
# read is not run again, and nothing is taken back (the turn stood: no failure put it up for another go).
rm "${STUB_FLAGS}/tool-then-empty"
touch "${STUB_FLAGS}/plain"
TAKEN_BACK="$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log" || true)"
CALLS_BEFORE="$(wc -l <"${STUB_LOG}" | tr -d ' ')"
[[ "$(toolonly admin admin '[{"role":"user","content":"Read the note."},{"role":"assistant","content":""},{"role":"user","content":"And now?"}]')" == "200" ]] || fail "the message after a turn whose only output is a tool call was not answered: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-admin.json")"
[[ "$(reply_content toolonly-admin)" == "One plain answer, no tools." ]] || fail "the message after a turn whose only output is a tool call did not get the model's answer: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-admin.json")"
[[ "$(tail -n +"$((CALLS_BEFORE + 1))" "${STUB_LOG}" | wc -l | tr -d ' ')" == "1" ]] || fail "the message after a turn whose only output is a tool call took more than one model call: $(tail -n +"$((CALLS_BEFORE + 1))" "${STUB_LOG}")"
[[ "$(tail -n 1 "${STUB_LOG}")" == *'"tools":1'* ]] || fail "after a turn whose only output is a tool call the model was not sent its tool result once: $(tail -n 1 "${STUB_LOG}")"
[[ "$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log" || true)" == "${TAKEN_BACK}" ]] || fail "the message after a turn whose only output is a tool call took that turn back"
rm "${STUB_FLAGS}/plain"
# No failure event for any of them; each has its reply stored.
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME);
let failed = 0, replies = 0;
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  if (typeof e.sessionKey !== "string" || !/conv-toolonly-/.test(e.sessionKey)) continue;
  if (e.role === "assistant") replies += 1;
  if (e.role === "event" && e.metadata && e.metadata.event === "routing_failed") failed += 1;
}
if (failed) { console.error(failed + " failure events for the turns whose only output is a tool call"); process.exit(1); }
if (replies !== 4) { console.error(replies + " replies stored for the 4 answered turns in the tool-only conversations"); process.exit(1); }
' || fail "a turn whose only output is a tool call is recorded as a failure"
# A call that says it ends on tool calls but carries none, and no text, is a turn with no tool call: the
# failed turn, and the owner is told the stop reason, as for any call that did not end on a plain stop.
touch "${STUB_FLAGS}/toolfinish-empty"
[[ "$(toolonly finish admin '[{"role":"user","content":"Say nothing."}]')" == "500" ]] || fail "a call that ended on tool calls with none and no text was answered $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-finish.json"), not with an error status"
[[ "$(error_message after-toolonly-finish)" == "${NO_TEXT} (stop reason: toolUse)" ]] || fail "the owner was not told the model returned no text, with its stop reason: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-finish.json")"
[[ "$(toolonly finish-user user '[{"role":"user","content":"Say nothing."}]')" == "500" ]] || fail "a regular user's call that ended on tool calls with none was not an error status"
[[ "$(error_message after-toolonly-finish-user)" == "the model did not answer: its provider returned an error" ]] || fail "a regular user was told more than that the model did not answer: $(head -c 300 "${TEMP_RUNTIME}/after-toolonly-finish-user.json")"
rm "${STUB_FLAGS}/toolfinish-empty"
# A scoped run's failure body carries neither the failure's text nor its kind (reason); the owner's carries both.
touch "${STUB_FLAGS}/empty-stop"
curl -s -o "${TEMP_RUNTIME}/empty-tenant-reason.json" -X POST -H 'content-type: application/json' -d '{"input":"Say nothing.","tenantId":"acme","userId":"u4"}' "${URL}/agents/default/runs"
if grep -q '"reason"' "${TEMP_RUNTIME}/empty-tenant-reason.json"; then fail "a tenant run's failure body carries the failure's reason: $(head -c 400 "${TEMP_RUNTIME}/empty-tenant-reason.json")"; fi
curl -s -o "${TEMP_RUNTIME}/empty-owner-reason.json" -X POST -H 'content-type: application/json' -d '{"input":"Say nothing."}' "${URL}/agents/default/runs"
grep -q '"reason": \?"no_text"' "${TEMP_RUNTIME}/empty-owner-reason.json" || fail "control: an owner run's failure body has no reason no_text: $(head -c 400 "${TEMP_RUNTIME}/empty-owner-reason.json")"
rm "${STUB_FLAGS}/empty-stop"
# A first attempt the provider failed and a retry that answered: the reply is a 200, and its provider
# diagnostics (which hold what the provider said, and the session file's path) go to the owner only,
# with credentials masked. A regular user and a scoped run get the reply without them.
touch "${STUB_FLAGS}/fail-once" "${STUB_FLAGS}/plain"
retried() { rm -f "${STUB_FLAGS}/failed-once"; curl -s -o "${TEMP_RUNTIME}/retried-$1.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-mindstone-user-role: $1" -H "x-mindstone-user-id: smoke-$1" -H "x-mindstone-conversation-id: conv-retried-$1" -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Try twice."}]}' "${URL}/v1/chat/completions"; }
[[ "$(retried admin)" == "200" ]] || fail "a retried turn was not answered for the owner: $(head -c 300 "${TEMP_RUNTIME}/retried-admin.json")"
grep -q 'One plain answer, no tools.' "${TEMP_RUNTIME}/retried-admin.json" || fail "control: the retry's answer is not the reply: $(head -c 300 "${TEMP_RUNTIME}/retried-admin.json")"
grep -q '"providerDiagnostics"' "${TEMP_RUNTIME}/retried-admin.json" && grep -q 'PROVIDER-DOWN' "${TEMP_RUNTIME}/retried-admin.json" || fail "control: the owner's reply does not carry the diagnostics with what the provider said, so the checks below prove nothing"
[[ "$(retried user)" == "200" ]] || fail "a retried turn was not answered for a regular user"
grep -q 'One plain answer, no tools.' "${TEMP_RUNTIME}/retried-user.json" || fail "a regular user did not get the retry's answer"
if grep -q 'PROVIDER-DOWN\|providerDiagnostics\|sessionFile' "${TEMP_RUNTIME}/retried-user.json"; then fail "a regular user was sent the provider diagnostics: $(grep -o '.\{60\}PROVIDER-DOWN.\{20\}' "${TEMP_RUNTIME}/retried-user.json" | head -1)"; fi
rm -f "${STUB_FLAGS}/failed-once"
[[ "$(curl -s -o "${TEMP_RUNTIME}/retried-tenant.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d '{"input":"Try twice.","tenantId":"acme","userId":"u2"}' "${URL}/agents/default/runs")" == "200" ]] || fail "a retried tenant run was not answered: $(head -c 300 "${TEMP_RUNTIME}/retried-tenant.json")"
grep -q 'One plain answer, no tools.' "${TEMP_RUNTIME}/retried-tenant.json" || fail "a tenant run did not get the retry's answer"
if grep -q 'PROVIDER-DOWN\|providerDiagnostics\|sessionFile' "${TEMP_RUNTIME}/retried-tenant.json"; then fail "a tenant run was sent the provider diagnostics"; fi
# Nor the ids of the chunks recall used, which name the gateway's own stores. (Recall runs for the owner
# and for scoped runs only, so today a regular user's reply has no recall record to strip: for them this
# holds a rule in place. The tenant run has one, and smoke-app-engine checks a scoped run with real hits.)
grep -q '"chunkIds"' "${TEMP_RUNTIME}/retried-admin.json" || fail "control: the owner's reply has no recall chunk ids, so the check below proves nothing: $(grep -o '"memoryRecall":{[^}]*}' "${TEMP_RUNTIME}/retried-admin.json" | head -c 300)"
for reply in retried-user retried-tenant; do
  if grep -q '"chunkIds"' "${TEMP_RUNTIME}/${reply}.json"; then fail "${reply}: a non-owner reply carries recall chunk ids"; fi
done
# (The runtime dir is looked for by its last segment: the path a reply carries is the resolved one,
# which need not be spelled like ${TEMP_RUNTIME}.)
RUNTIME_NAME="$(basename "${TEMP_RUNTIME}")"
# No reply to a non-owner names a path on the host: not the identity files', not anything under the runtime dir.
grep -q '"identityPath"' "${TEMP_RUNTIME}/retried-admin.json" && grep -qF "${RUNTIME_NAME}" "${TEMP_RUNTIME}/retried-admin.json" || fail "control: the owner's reply does not carry the identity file's path, so the checks below prove nothing: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(JSON.stringify(b.mindstone&&b.mindstone.identityContext))' "${TEMP_RUNTIME}/retried-admin.json")"
for reply in retried-user retried-tenant; do
  if grep -q '"identityPath"\|"userPath"' "${TEMP_RUNTIME}/${reply}.json" || grep -qF "${RUNTIME_NAME}" "${TEMP_RUNTIME}/${reply}.json"; then fail "${reply}: a non-owner reply names a path on the host: $(grep -o '"identityContext":{[^}]*}' "${TEMP_RUNTIME}/${reply}.json" | head -c 300)"; fi
  grep -q '"identityContext"' "${TEMP_RUNTIME}/${reply}.json" || fail "${reply}: the reply lost its identity context altogether"
done
rm -f "${STUB_FLAGS}/failed-once"
curl -s -o "${TEMP_RUNTIME}/retried-ownerrun.json" -X POST -H 'content-type: application/json' -d '{"input":"Try twice."}' "${URL}/agents/default/runs"
grep -q '"providerDiagnostics"' "${TEMP_RUNTIME}/retried-ownerrun.json" || fail "an owner run lost its provider diagnostics"
rm -f "${STUB_FLAGS}/failed-once"
[[ "$(curl -s -o "${TEMP_RUNTIME}/retried-responses-user.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' -H 'x-mindstone-conversation-id: conv-retried-responses' -d '{"model":"mindstone/default","input":"Try twice."}' "${URL}/v1/responses")" == "200" ]] || fail "a retried /v1/responses turn was not answered for a regular user"
if grep -q 'PROVIDER-DOWN\|providerDiagnostics\|sessionFile' "${TEMP_RUNTIME}/retried-responses-user.json"; then fail "a regular user was sent the provider diagnostics on /v1/responses"; fi
if grep -q '"chunkIds"' "${TEMP_RUNTIME}/retried-responses-user.json"; then fail "/v1/responses: a regular user's reply carries recall chunk ids"; fi
if grep -q '"identityPath"\|"userPath"' "${TEMP_RUNTIME}/retried-responses-user.json" || grep -qF "${RUNTIME_NAME}" "${TEMP_RUNTIME}/retried-responses-user.json"; then fail "/v1/responses: a regular user's reply names a path on the host"; fi
for scoped in '{"input":"Try twice.","appId":"app1"}' '{"input":"Try twice.","userId":"u9"}'; do
  rm -f "${STUB_FLAGS}/failed-once"
  [[ "$(curl -s -o "${TEMP_RUNTIME}/retried-scoped.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -d "${scoped}" "${URL}/agents/default/runs")" == "200" ]] || fail "a retried scoped run was not answered: ${scoped}"
  if grep -q 'PROVIDER-DOWN\|providerDiagnostics\|sessionFile' "${TEMP_RUNTIME}/retried-scoped.json"; then fail "a scoped run was sent the provider diagnostics: ${scoped}"; fi
  if grep -q '"identityPath"\|"userPath"' "${TEMP_RUNTIME}/retried-scoped.json" || grep -qF "${RUNTIME_NAME}" "${TEMP_RUNTIME}/retried-scoped.json"; then fail "a scoped run's reply names a path on the host: ${scoped}"; fi
done
# The credential in the provider's error is masked in every answer and in the reply entries of the gateway's transcripts.
# (Pi's own session files on the host keep what the provider said, as given; they are not served.)
RETRIED_TRANSCRIPTS="$(grep -rl 'Try twice' "${TEMP_RUNTIME}" --include='*.jsonl' 2>/dev/null | grep -v '/pi-sessions/' || true)"
[[ -n "${RETRIED_TRANSCRIPTS}" ]] || fail "control: no gateway transcript of the retried turns was found"
grep -q 'PROVIDER-DOWN' ${RETRIED_TRANSCRIPTS} || fail "control: the stored diagnostics do not hold what the provider said"
if grep -q 'tokABC123def456GHI789' "${TEMP_RUNTIME}"/retried-*.json ${RETRIED_TRANSCRIPTS}; then fail "a credential from a failed attempt's error was sent or stored with a reply"; fi
rm -f "${STUB_FLAGS}/fail-once" "${STUB_FLAGS}/failed-once" "${STUB_FLAGS}/plain"

# The model call breaks once and its retry succeeds: the start the retry repeats is not shown twice,
# and what was shown is the whole reply, as stored.
touch "${STUB_FLAGS}/break-once"
stream retried conv-stream-5 "What does the note say?"
EXPECTED="${EXPECTED}" check retried '
if (r.text !== process.env.EXPECTED) bad.push("a retried model call did not leave the reply as it is when nothing fails");
if (!r.done || r.finish !== "stop") bad.push("no stop chunk and [DONE]");
' || fail "a model call that fails once and is retried"
[[ -f "${STUB_FLAGS}/broke" ]] || fail "the stub never broke a call: the retry case tested nothing"
STORED="$(stored)"
[[ "${STORED}" == "${EXPECTED}" ]] || fail "after a retried model call the stored reply is not what was streamed (the broken-off text was kept?): $(printf '%s' "${STORED}" | head -c 400)"
rm "${STUB_FLAGS}/break-once"

echo "PASS: a streamed reply arrives as it is written; text before a tool call is shown and kept; a proposal block is never shown; what is shown is what is stored; whitespace at the ends is not shown; line breaks sent as their own deltas are kept; a failure part way keeps the text, says so, and stores the text; a retried model call is not shown twice, and one that says something else follows the broken-off text; a model that never answers says the reply stopped; a model that finishes with no text is a failed turn with nothing stored, and the conversation goes on; a turn whose only output is a tool call is still an empty reply and the next message carries on from it; a call that ends on tool calls with none is a failed turn whose stop reason the owner is told; a scoped run is not sent the failure reason; a reply that is only a proposal block is the Approvals line; without stream the answer is JSON"
