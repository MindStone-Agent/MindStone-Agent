#!/usr/bin/env bash
# Stopped-proposal smoke: a reply that is stopped (the client went away, or the turn was aborted) while it had
# proposal text says so, and a proposal block on a chat that can't propose that kind is said too, never dropped
# unsaid. A reply whose last model call broke off, after the turn finished, is decided as usual.
#   - a streamed turn stopped mid-block (a skill block written on its text's line, the client gone): the
#     stored reply is the shown text, then STOPPED_PROPOSAL_NOTE; nothing is put up for approval
#   - a completed block, then more text, then the stop: the same note (a stopped reply is never put up for
#     approval); a stop before any text was shown, in a block: the note alone
#   - a stop while a fence name is still being written ("```mindstone-ski", held): the status and the note
#   - a stop after a proposal example shown as written (a quote), or after plain prose: no note; a stop while
#     an example (a quote, an open code block) is still being written: no note, and "Still writing…"
#   - a stop after a block read fail safe: the note
#   - a turn aborted through POST /chat/abort mid-block (nothing stores its reply): the stream ends with the
#     note, then the stopped line
#   - a turn that isn't stopped, with a complete skill block: recorded, the approvals line, no stop note
#     (the path before this change, unchanged)
#   - a hold over a second on proposal text: one "reply_held" status, "Writing a proposal for your
#     approval…"; a hold on a bare fence line (no proposal text): "Still writing…"; a shown line that
#     mentions a fence name and ends in a space, then a pause: no status
#   - a reply whose last model call breaks off mid-block: the stream shows what the stored reply decided (its
#     refusal note), then the stopped line; after a complete block: recorded, the approvals line
#   - a non-owner's turn with a skill block, a persona block, both, and a streamed one: the note for the
#     kind(s) refused, nothing recorded; an owner's turn has no such note; an owner's App Engine run (a skill
#     can be proposed, a persona can't): the persona note for a persona block, a skill block recorded
# A stub OpenAI-compatible provider on base+128 writes each reply in timed pieces; the gateway is on base+127.
# Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-stopped-proposal-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 127))"
STUB_PORT="$((SMOKE_PORT_BASE + 128))"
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
echo "== Stopped-proposal smoke test =="
[[ "${SMOKE_SKIP_BUILD:-}" == 1 ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
: >"${STUB_LOG}"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
fail() { echo "FAIL: $*" >&2; echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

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

# The stub provider. The question names a reply plan: pieces of text written at a set pace, and for
# "break-*" plans, the connection destroyed after the last piece (a model call that broke off).
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
const log = (line) => fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(line) + "\n");
const B = "```";
const intro = "Here is the \"Chat check phrase\" skill, drafted to your spec. I filled in the goal, when-to-use trigger, and outputs";
const skill = JSON.stringify({ id: "chat-check-phrase", label: "Chat check phrase", description: "Replies with the chat check phrase.", goal: "Reply with the phrase when asked.", instructions: "When asked for the chat check phrase, reply with exactly umber-plover-3662." });
const persona = JSON.stringify({ id: "wren", name: "Wren", voice: "Plain and short." });
const slowly = (text, size, ms) => Array.from({ length: Math.ceil(text.length / size) }, (_, i) => [text.slice(i * size, (i + 1) * size), ms]);
const plans = {
  // A skill block on its text line, written slowly: the client goes away in the middle of it.
  "stop mid block": [[intro, 0], ...slowly(" " + B + "mindstone-skill-proposal " + skill + "\n" + B + "\n\nApprove it and it is installed.", 6, 80)],
  // A complete block, then slow prose: the client goes away during the prose.
  // (Text after a block is not shown piece by piece, so the client leaves on a timer, during the prose.)
  "stop after block": [[intro, 0], [" " + B + "mindstone-skill-proposal " + skill + "\n" + B + "\n\n", 100], ...slowly("More words come here, slowly, one piece at a time, for a good while yet, and then some more.", 4, 120)],
  // A proposal example shown as written (a quote), then slow prose.
  "stop after example": [["Use this form:\n\n> " + B + "mindstone-skill-proposal {\"id\":\"example\"}\n\n", 0], ...slowly("More words come here, slowly, one piece at a time, for a while yet.", 6, 120)],
  "stop plain": slowly("Plain words come here, slowly, one piece at a time, for a while yet.", 6, 120),
  // A proposal example still being written (a quote, then an open code block), held a while, then stopped.
  "stop in quoted example": [["Use this form:\n\n> " + B + "mindstone-skill-proposal {\"id\":\"ex", 0], ["", 4000], ["ample\"}\n\nThat is the form.", 0]],
  "stop in code example": [["Use this form:\n\n" + B + "\n" + B + "mindstone-skill-proposal {\"id\":\"ex", 0], ["", 4000], ["ample\"}\n" + B + "\n\nThat is the form.", 0]],
  // A block after a quote nested too deep to read: read fail safe, never proposed; then slow prose.
  "stop after unread block": [["Intro line.\n\n" + ">".repeat(40) + " deep\n\n", 0], [B + "mindstone-skill-proposal\n" + skill + "\n" + B + "\n\n", 100], ...slowly("More words come here, slowly, one piece at a time, for a good while yet.", 4, 120)],
  // Not stopped: a complete block written over more than a second (a held stream that says so).
  "whole block": [[intro + ":\n\n" + B + "mindstone-skill-proposal\n", 0], ...slowly(skill, 12, 100), ["\n" + B + "\n\nApprove it and it is installed.", 0]],
  // Not stopped: a bare fence line held over a second, then its code (no proposal text).
  // (A fence line is read, and held, once the line after it has begun.)
  "bare fence": [["Run this:\n" + B + "\nn", 0], ["", 1500], ["pm i\n" + B + "\n\nDone.", 0]],
  // The model call breaks off in the middle of a block.
  "break mid block": [[intro, 0], ...slowly(" " + B + "mindstone-skill-proposal " + skill.slice(0, 80), 8, 60)],
  // Whole replies at once, for the non-owner and owner turns.
  "skill block": [[intro + " " + B + "mindstone-skill-proposal " + skill + "\n" + B + "\n\nThat is it.", 0]],
  "persona block": [["Here is the persona:\n\n" + B + "mindstone-persona-proposal\n" + persona + "\n" + B + "\n\nThat is it.", 0]],
  "both blocks": [[intro + " " + B + "mindstone-skill-proposal " + skill + "\n" + B + "\n\nAnd the persona:\n\n" + B + "mindstone-persona-proposal\n" + persona + "\n" + B + "\n\nThat is it.", 0]],
  // A slow skill block on its own lines, for a turn aborted through POST /chat/abort.
  "abort mid block": [["Here it is:\n\n" + B + "mindstone-skill-proposal\n", 0], ...slowly(skill, 6, 120)],
  // A complete block, then prose, then the model call breaks off: decided as usual (the block is recorded).
  "break after block": [[intro + " " + B + "mindstone-skill-proposal " + skill + "\n" + B + "\n\n", 0], ...slowly("More words come here.", 4, 60)],
  // The reply opens with a slow skill block: nothing is shown before the client goes away.
  "stop before any text": [[B + "mindstone-skill-proposal\n", 0], ...slowly(skill, 6, 120)],
  // A fence name still being written, held four seconds, then the client goes away.
  "stop at partial opener": [["Here it is:\n\n" + B + "mindstone-ski", 0], ["", 4000], ["ll-proposal\n" + skill + "\n" + B + "\n", 0]],
  // A bare fence at "m" (markdown, mermaid, matlab all start so), held four seconds, then the client goes away.
  "stop at bare m": [["Example:\n\n" + B + "m", 0], ["", 4000], ["ermaid\ngraph TD\n" + B + "\n", 0]],
  // A shown line that mentions a fence name and ends in a space, then a pause: nothing is held.
  "inline mention": [["Use `mindstone-skill-proposal` blocks for that. ", 0], ["", 1500], ["Done.", 0]],
};
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const asked = ((Array.isArray(body.messages) ? body.messages : []).filter((m) => m.role === "user").map(text).at(-1) || "").trim();
    const plan = plans[asked] || [["quick reply to: " + asked, 0]];
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    log({ at: "start", asked });
    let i = 0, closed = false;
    res.on("close", () => { if (!closed) log({ at: "cut", asked, pieces: i }); closed = true; });
    const next = () => {
      if (closed) return;
      if (i >= plan.length) {
        if (asked.startsWith("break")) { closed = true; log({ at: "broke", asked }); res.destroy(); return; }
        res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); closed = true; log({ at: "done", asked }); return;
      }
      const [piece, ms] = plan[i]; i += 1;
      setTimeout(() => { if (closed) return; if (piece) res.write(chunk(i === 1 ? { role: "assistant", content: piece } : { content: piece }, null)); next(); }, ms);
    };
    next();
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
curl -sf "${URL}/health" >/dev/null || fail "the gateway didn't start"

URL="${URL}" STUB_LOG="${STUB_LOG}" TEMP_RUNTIME="${TEMP_RUNTIME}" node --input-type=module <<'JS' || fail "see above"
import fs from "node:fs";
import path from "node:path";
const core = await import(process.cwd() + "/packages/mindstone-core/dist/index.js");
const { ApprovalStore } = core;
// The approved texts, word for word.
const STOPPED_PROPOSAL_NOTE = "(The reply was stopped, so its proposal wasn't put up for approval.)";
const PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Skill and persona proposals can't be made from this chat, so neither was put up for approval.)";
const SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Skill proposals can't be made from this chat, so the skill wasn't put up for approval.)";
const PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Persona proposals can't be made from this chat, so the persona wasn't put up for approval.)";
const failures = [];
const check = async (name, fn) => {
  try { await fn(); console.log("PASS " + name); } catch (error) { failures.push(name); console.log("FAIL " + name + ": " + (error instanceof Unmet ? "" : "CRASH ") + (error instanceof Error ? error.message : String(error))); }
};
// An unmet check, as opposed to an exception thrown inside one (a crash, which never counts as a mutant's kill).
class Unmet extends Error {}
const ok = (condition, message) => { if (!condition) throw new Unmet(message); };
await check("core has the notes, word for word, among the exact notes a model can't write itself", async () => {
  const notes = { STOPPED_PROPOSAL_NOTE, PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE };
  for (const [name, text] of Object.entries(notes)) {
    ok(core[name] === text, "not word for word: " + name + ": " + JSON.stringify(core[name]));
    const stripped = core.stripGatewayNotes("Words.\n\n" + text);
    ok(stripped.trim() === "Words.", "a model-written copy is kept: " + name + ": " + JSON.stringify(stripped));
  }
});
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const stubLog = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const request = (conversation, content, options = {}) => fetch(process.env.URL + "/v1/chat/completions", {
  method: "POST",
  headers: { "content-type": "application/json", "x-mindstone-user-id": options.user ?? "smoke-admin", "x-mindstone-user-role": options.role ?? "admin", "x-mindstone-conversation-id": conversation },
  body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content }], ...(options.stream ? { stream: true } : {}) }),
  signal: options.signal ?? AbortSignal.timeout(60000),
});
// The stream's chunks: the reply text, and each status with its text.
let partial;
async function readStream(response, until) {
  const reader = response.body.getReader(); const decoder = new TextDecoder();
  let buffered = "";
  const statuses = [];
  partial = { text: "", statuses };
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    buffered += decoder.decode(value, { stream: true });
    let at;
    while ((at = buffered.indexOf("\n\n")) >= 0) {
      const event = buffered.slice(0, at); buffered = buffered.slice(at + 2);
      const data = event.replace(/^data: /, "");
      if (data === "[DONE]") continue;
      let parsed; try { parsed = JSON.parse(data); } catch { continue; }
      const delta = parsed.choices?.[0]?.delta ?? {};
      if (typeof delta.content === "string") partial.text += delta.content;
      if (parsed.mindstone?.status) statuses.push({ status: parsed.mindstone.status, text: delta.reasoning_content ?? "" });
    }
    if (until && until(partial.text)) return { ...partial, reader };
  }
  return partial;
}
// A streamed turn the client leaves once `seen` is on screen, after `waitMs` more.
// The stream is read, statuses and all, until the client leaves.
async function stoppedTurn(conversation, question, seen, waitMs) {
  const stop = new AbortController();
  const response = await request(conversation, question, { stream: true, signal: stop.signal });
  ok(response.status === 200, "status " + response.status);
  let timer;
  const seenNow = typeof seen === "function" ? () => seen(partial) : () => partial.text.includes(seen);
  const got = await readStream(response, () => { if (seenNow() && !timer) timer = setTimeout(() => stop.abort(), waitMs); return false; }).catch((error) => {
    if (stop.signal.aborted) return partial;
    throw error;
  });
  ok(timer, "the stream ended before " + (typeof seen === "function" ? "its cue" : JSON.stringify(seen)) + " was shown: " + JSON.stringify(got.text));
  ok(stop.signal.aborted, "the reply ended before the client left: " + JSON.stringify(got.text));
  const until = Date.now() + 8000;
  while (!stubLog().some((l) => l.asked === question && (l.at === "cut" || l.at === "done"))) { if (Date.now() > until) throw new Error("the provider never saw the stop"); await sleep(50); }
  await sleep(400);
  return got;
}
// The assistant entries the gateway stored for a conversation, in order.
function stored(conversation) {
  const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
  walk(process.env.TEMP_RUNTIME + "/mindstone");
  const entries = [];
  for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
    if (e.role === "assistant" && typeof e.sessionKey === "string" && e.sessionKey.includes(conversation)) entries.push(e);
  }
  return entries.sort((a, b) => String(a.createdAt ?? a.timestamp ?? "").localeCompare(String(b.createdAt ?? b.timestamp ?? "")));
}
const pendingFor = (conversation) => new ApprovalStore().pending().filter((action) => String(action.sessionKey ?? "").includes(conversation));

await check("a turn stopped in the middle of a skill block written on its text's line: held a while, it said a proposal was being written; the stored reply is the shown text, then the stopped-proposal note; nothing is put up for approval", async () => {
  const got = await stoppedTurn("conv-mid", "stop mid block", "and outputs", 2200);
  ok(got.statuses.length === 1 && got.statuses[0].status === "reply_held" && got.statuses[0].text === "Writing a proposal for your approval\u2026\n", "the statuses: " + JSON.stringify(got.statuses));
  const entry = stored("conv-mid").at(-1);
  ok(entry && entry.metadata?.stopped === true, "no stopped reply stored: " + JSON.stringify(stored("conv-mid")));
  ok(entry.text.endsWith("and outputs\n\n" + STOPPED_PROPOSAL_NOTE), "the stopped reply: " + JSON.stringify(entry.text));
  ok(!entry.text.includes("mindstone-skill-proposal") && !got.text.includes("mindstone-skill-proposal"), "the block was shown or stored raw");
  ok(pendingFor("conv-mid").length === 0, "something was put up for approval: " + JSON.stringify(pendingFor("conv-mid")));
});
await check("a turn stopped after a complete skill block, in the prose after it: the same note; nothing is put up for approval", async () => {
  await stoppedTurn("conv-after", "stop after block", "and outputs", 900);
  const entry = stored("conv-after").at(-1);
  ok(entry && entry.metadata?.stopped === true && entry.text.endsWith("\n\n" + STOPPED_PROPOSAL_NOTE) && entry.text.includes("and outputs"), "the stopped reply: " + JSON.stringify(entry?.text));
  ok(pendingFor("conv-after").length === 0, "something was put up for approval: " + JSON.stringify(pendingFor("conv-after")));
});
await check("a turn stopped after a proposal example shown as written (a quote): no note", async () => {
  const got = await stoppedTurn("conv-example", "stop after example", "More words", 300);
  ok(got.text.includes("> ```mindstone-skill-proposal"), "control: the example wasn't shown: " + JSON.stringify(got.text));
  const entry = stored("conv-example").at(-1);
  ok(entry && entry.metadata?.stopped === true && !entry.text.includes(STOPPED_PROPOSAL_NOTE), "the stopped reply: " + JSON.stringify(entry?.text));
});
await check("a turn stopped while a proposal example is still being written (a quote, an open code block), held a while: no note, and the hold said only \"Still writing\u2026\"", async () => {
  for (const [conversation, question] of [["conv-quoted", "stop in quoted example"], ["conv-code", "stop in code example"]]) {
    const got = await stoppedTurn(conversation, question, "Use this form:", 1800);
    ok(!got.text.includes("mindstone-skill-proposal"), conversation + ": control: the example line was shown before it ended: " + JSON.stringify(got.text));
    ok(got.statuses.length === 1 && got.statuses[0].text === "Still writing\u2026\n", conversation + ": the statuses: " + JSON.stringify(got.statuses));
    const entry = stored(conversation).at(-1);
    ok(entry && entry.metadata?.stopped === true && !entry.text.includes(STOPPED_PROPOSAL_NOTE), conversation + ": the stopped reply: " + JSON.stringify(entry?.text));
  }
});
await check("a turn stopped after a block that is read fail safe (after a quote nested too deep): the stopped-proposal note", async () => {
  await stoppedTurn("conv-unread", "stop after unread block", "Intro line.", 900);
  const entry = stored("conv-unread").at(-1);
  ok(entry && entry.metadata?.stopped === true && entry.text.startsWith("Intro line.") && entry.text.endsWith("\n\n" + STOPPED_PROPOSAL_NOTE), "the stopped reply: " + JSON.stringify(entry?.text));
  ok(pendingFor("conv-unread").length === 0, "something was put up for approval");
});
await check("a turn of plain prose, stopped: no note", async () => {
  await stoppedTurn("conv-plain", "stop plain", "Plain words", 300);
  const entry = stored("conv-plain").at(-1);
  ok(entry && entry.metadata?.stopped === true && !entry.text.includes(STOPPED_PROPOSAL_NOTE), "the stopped reply: " + JSON.stringify(entry?.text));
});
await check("a turn that isn't stopped, with a complete skill block written over a second: recorded, the approvals line, one reply_held status saying a proposal is being written, no stop note", async () => {
  const response = await request("conv-whole", "whole block", { stream: true });
  const got = await readStream(response);
  ok(got.text.includes("and outputs:") && got.text.includes("Approve it and it is installed.") && got.text.includes(core.CONSOLE_APPROVALS_NOTE) && !got.text.includes(STOPPED_PROPOSAL_NOTE) && !got.text.includes("mindstone-skill-proposal"), "the streamed reply: " + JSON.stringify(got.text));
  ok(got.statuses.length === 1 && got.statuses[0].status === "reply_held" && got.statuses[0].text === "Writing a proposal for your approval…\n", "the statuses: " + JSON.stringify(got.statuses));
  ok(pendingFor("conv-whole").some((action) => action.kind === "skill_install"), "the skill wasn't put up for approval");
  const entry = stored("conv-whole").at(-1);
  ok(entry && entry.metadata?.stopped !== true && entry.text.endsWith(core.CONSOLE_APPROVALS_NOTE), "the stored reply: " + JSON.stringify(entry?.text));
});
await check("a hold on a bare fence line (no proposal text): one reply_held status, still \"Still writing…\"", async () => {
  const response = await request("conv-bare", "bare fence", { stream: true });
  const got = await readStream(response);
  ok(got.text.includes("npm i") && got.text.includes("Done."), "the streamed reply: " + JSON.stringify(got.text));
  ok(got.statuses.length === 1 && got.statuses[0].text === "Still writing…\n", "the statuses: " + JSON.stringify(got.statuses));
});
await check("a reply whose model call breaks off in the middle of a block: the stream shows the stored reply's refusal note, then the stopped line; nothing is put up for approval", async () => {
  const response = await request("conv-break", "break mid block", { stream: true });
  const got = await readStream(response);
  ok(got.text.includes("and outputs") && got.text.includes(core.SKILL_REFUSED_NOTE_START) && /\[The reply stopped here[^\]]*\]$/.test(got.text.trim()), "the streamed reply: " + JSON.stringify(got.text));
  ok(got.text.indexOf(core.SKILL_REFUSED_NOTE_START) < got.text.indexOf("[The reply stopped here"), "the refusal note isn't before the stopped line: " + JSON.stringify(got.text));
  ok(!got.text.includes(STOPPED_PROPOSAL_NOTE), "the stream says nothing was put up, where the stored reply decided: " + JSON.stringify(got.text));
  ok(pendingFor("conv-break").length === 0, "something was put up for approval");
});
await check("a reply whose model call breaks off after a complete block: decided as usual (recorded, the approvals line), then the stopped line; no stopped-proposal note", async () => {
  const got = await readStream(await request("conv-break-after", "break after block", { stream: true }));
  ok(got.text.includes(core.CONSOLE_APPROVALS_NOTE) && /\[The reply stopped here[^\]]*\]$/.test(got.text.trim()) && !got.text.includes(STOPPED_PROPOSAL_NOTE), "not decided as usual: " + JSON.stringify(got.text));
  ok(pendingFor("conv-break-after").some((action) => action.kind === "skill_install"), "not decided as usual: the skill wasn't put up for approval");
});
await check("a turn stopped before any text was shown, in a skill block: the stored reply is the note alone", async () => {
  await stoppedTurn("conv-first", "stop before any text", (got) => got.statuses.length > 0, 300);
  const entry = stored("conv-first").at(-1);
  ok(entry && entry.metadata?.stopped === true && entry.text === STOPPED_PROPOSAL_NOTE, "not the note alone: " + JSON.stringify(entry?.text));
  ok(pendingFor("conv-first").length === 0, "something was put up for approval");
});
await check("a turn stopped while a fence name is still being written, held a while: it said a proposal was being written, and the stored reply ends with the note", async () => {
  const got = await stoppedTurn("conv-opener", "stop at partial opener", "Here it is:", 1800);
  const entry = stored("conv-opener").at(-1);
  ok(entry && entry.metadata?.stopped === true && entry.text === "Here it is:\n\n" + STOPPED_PROPOSAL_NOTE, "no note after the partial opener: " + JSON.stringify(entry?.text));
  ok(got.statuses.length === 1 && got.statuses[0].text === "Writing a proposal for your approval\u2026\n", "the statuses: " + JSON.stringify(got.statuses));
});
await check("a turn stopped at a bare fence and \"m\" (a language name, not yet a proposal): no note, and no proposal status", async () => {
  const got = await stoppedTurn("conv-bare-m", "stop at bare m", "Example:", 1800);
  const entry = stored("conv-bare-m").at(-1);
  ok(entry && entry.metadata?.stopped === true && !entry.text.includes(STOPPED_PROPOSAL_NOTE), "a note for a bare m: " + JSON.stringify(entry?.text));
  ok(got.statuses.every((status) => !status.text.startsWith("Writing a proposal")), "a proposal status for a bare m: " + JSON.stringify(got.statuses));
});
await check("a shown line that mentions a fence name and ends in a space, then a pause: no status (nothing is held)", async () => {
  const got = await readStream(await request("conv-inline", "inline mention", { stream: true }));
  ok(got.text.includes("blocks for that.") && got.text.includes("Done."), "control: the reply: " + JSON.stringify(got.text));
  ok(got.statuses.length === 0, "a status with nothing held: " + JSON.stringify(got.statuses));
});
// The session key a conversation's turn runs in, read from its transcript (the user entry is written first).
async function sessionKeyFor(conversation) {
  const until = Date.now() + 8000;
  for (;;) {
    const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
    walk(process.env.TEMP_RUNTIME + "/mindstone");
    for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
      let e; try { e = JSON.parse(line); } catch { continue; }
      if (typeof e.sessionKey === "string" && e.sessionKey.includes(conversation)) return e.sessionKey;
    }
    if (Date.now() > until) throw new Unmet("no session key found for " + conversation);
    await sleep(100);
  }
}
await check("a streamed turn aborted (POST /chat/abort) in the middle of a skill block: the stream ends with the note, then the stopped line; nothing is put up for approval", async () => {
  const response = await request("conv-abort", "abort mid block", { stream: true });
  ok(response.status === 200, "status " + response.status);
  const reading = readStream(response);
  const key = await sessionKeyFor("conv-abort");
  await sleep(1800);
  const abort = await fetch(process.env.URL + "/chat/abort", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ sessionKey: key }) });
  const abortBody = await abort.json().catch(() => ({}));
  ok(abortBody.aborted === true, "control: the abort found no run: " + abort.status + " " + JSON.stringify(abortBody));
  const got = await reading;
  ok(got.text.includes("Here it is:") && !got.text.includes("mindstone-skill-proposal"), "control: the stream: " + JSON.stringify(got.text));
  ok(got.text.includes("Here it is:\n\n" + STOPPED_PROPOSAL_NOTE + "\n\n[The reply stopped here"), "no note before the stopped line: " + JSON.stringify(got.text));
  ok(pendingFor("conv-abort").length === 0, "something was put up for approval");
});
// A streamed turn aborted mid-block, with something run while it is in flight; returns the stream.
async function abortedTurn(conversation, during) {
  const response = await request(conversation, "abort mid block", { stream: true });
  ok(response.status === 200, "status " + response.status);
  const reading = readStream(response);
  const key = await sessionKeyFor(conversation);
  if (during) await during();
  await sleep(1800);
  const abort = await fetch(process.env.URL + "/chat/abort", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ sessionKey: key }) });
  const abortBody = await abort.json().catch(() => ({}));
  ok(abortBody.aborted === true, "control: the abort found no run: " + abort.status + " " + JSON.stringify(abortBody));
  return reading;
}
await check("an aborted turn in a conversation with an EARLIER pending approval still ends with the note (only this turn's approvals count)", async () => {
  const first = await request("conv-abort-earlier", "skill block");
  ok(first.status === 200 && pendingFor("conv-abort-earlier").length === 1, "control: the earlier turn's approval wasn't recorded");
  const got = await abortedTurn("conv-abort-earlier");
  ok(got.text.includes(STOPPED_PROPOSAL_NOTE + "\n\n[The reply stopped here"), "an earlier approval suppressed the note: " + JSON.stringify(got.text));
});
await check("an aborted turn while ANOTHER conversation records an approval still ends with the note (only this session's approvals count)", async () => {
  const got = await abortedTurn("conv-abort-other", async () => {
    await sleep(200);
    const other = await request("conv-other-records", "skill block");
    ok(other.status === 200 && pendingFor("conv-other-records").length === 1, "control: the other conversation's approval wasn't recorded");
  });
  ok(got.text.includes(STOPPED_PROPOSAL_NOTE + "\n\n[The reply stopped here"), "another session's approval suppressed the note: " + JSON.stringify(got.text));
});
await check("a non-owner's turn with a skill block, one with a persona block, one with both, and a streamed one: the reply says that kind can't be made from this chat; nothing is recorded", async () => {
  for (const [conversation, question, note] of [["conv-user-skill", "skill block", SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE], ["conv-user-persona", "persona block", PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE], ["conv-user-both", "both blocks", PROPOSALS_NOT_FROM_THIS_CHAT_NOTE]]) {
    const response = await request(conversation, question, { role: "user", user: "smoke-user" });
    const body = await response.json();
    ok(response.status === 200, conversation + ": status " + response.status + " " + JSON.stringify(body).slice(0, 300));
    const reply = body.choices[0].message.content;
    ok(reply.endsWith(note) && reply.includes("That is it.") && !reply.includes("-proposal"), "wrong note: " + conversation + ": " + JSON.stringify(reply));
    ok(pendingFor(conversation).length === 0, conversation + ": something was put up for approval");
  }
  // Streamed, the block is held back and the end of the stream carries the note.
  const streamed = await readStream(await request("conv-user-stream", "skill block", { role: "user", user: "smoke-user", stream: true }));
  ok(streamed.text.endsWith(SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE) && streamed.text.includes("That is it.") && !streamed.text.includes("-proposal"), "wrong note: streamed: " + JSON.stringify(streamed.text));
  ok(pendingFor("conv-user-stream").length === 0, "streamed: something was put up for approval");
});
await check("an owner's turn with the same skill block: recorded, and no can't-be-made note", async () => {
  const response = await request("conv-owner-skill", "skill block");
  const body = await response.json();
  const reply = body.choices[0].message.content;
  ok(!/can't be made from this chat/.test(reply) && reply.endsWith(core.CONSOLE_APPROVALS_NOTE), "a note on the owner's turn: " + JSON.stringify(reply));
  ok(pendingFor("conv-owner-skill").some((action) => action.kind === "skill_install"), "the skill wasn't put up for approval");
});
await check("an owner's App Engine run (POST /agents/default/runs, where a skill can be proposed and a persona can't): a persona block gets the persona note; a skill block is recorded with no note", async () => {
  const run = async (input) => {
    const response = await fetch(process.env.URL + "/agents/default/runs", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ input }) });
    const body = await response.json();
    ok(response.status === 200, "control: status " + response.status + " " + JSON.stringify(body).slice(0, 300));
    return { text: body.entry?.text ?? "", sessionKey: body.sessionKey };
  };
  const persona = await run("persona block");
  ok(persona.text.endsWith(PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE) && !persona.text.includes("-proposal"), "wrong note: persona: " + JSON.stringify(persona.text));
  const before = new ApprovalStore().pending().length;
  const skill = await run("skill block");
  ok(!/can't be made from this chat/.test(skill.text), "a note on the skill: " + JSON.stringify(skill.text));
  ok(new ApprovalStore().pending().length > before, "the skill wasn't put up for approval");
});

if (failures.length) { console.log("Stopped-proposal smoke failed: " + failures.length + " check(s): " + failures.join("; ")); process.exit(1); }
console.log("Stopped-proposal smoke test passed.");
JS
