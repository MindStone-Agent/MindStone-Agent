#!/usr/bin/env bash
# Proposal repair smoke (#448): a proposal block refused for what it holds gets one corrected try, in the same
# turn, through an isolated brief call, before the reply is stored.
#   - per kind (skill, persona, memory, calendar): the first block invalid, the repair valid: the card, the approvals
#     line, one repair call, counted as proposal_repair usage, a proposal_repair event (repaired)
#   - an unreadable skill block repaired; a skill and a memory block refused in one reply: one call, two cards
#   - the repair still invalid: today's note, nothing recorded, exactly one repair call (the cap)
#   - a repair answer with no block: today's note; a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS: today's note
#   - no leakage: neither the stream nor the stored reply holds a block or the repair's text; the agent's session
#     holds no repair turn
#   - a stop during the repair: a stopped reply, nothing recorded
#   - never on a non-owner's turn, a reply cut at the length limit, or a reply whose blocks are valid
#   - the next turn after a still-invalid skill is told why (the skill feedback line); the instructions give each list
#     field's exact shape with an example, at the code's caps
#   - network proposals: the candidate and rebuild logic, offline (a network proposal needs the sandbox stack)
# A stub OpenAI-compatible provider on base+130 answers the turn and the repair call; the gateway is on base+129.
# Synthetic text only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-proposal-repair-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 129))"
STUB_PORT="$((SMOKE_PORT_BASE + 130))"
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
echo "== Proposal repair smoke test =="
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

# The stub provider. A chat call's reply is chosen by the user's question; a repair call (its system text starts
# "You correct proposal blocks") is answered by the markers in the block it carries.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
const log = (line) => fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(line) + "\n");
const B = "```";
const fence = (kind, json) => B + "mindstone-" + kind + "-proposal\n" + json + "\n" + B;
const validSkill = JSON.stringify({ id: "repaired-skill", label: "Repaired skill", description: "A skill the repair fixed.", whenToUse: ["When asked."], outputs: ["A reply."], safetyNotes: [] });
const validPersona = JSON.stringify({ id: "wren", name: "Wren", voice: "Plain and short.", components: { skills: ["qa"] } });
const validMemory = JSON.stringify({ path: "coffee.md", content: "The owner takes coffee black." });
const validCalendar = JSON.stringify({ operation: "create", resource: "event", data: { summary: "Team sync", start: { dateTime: "2026-01-15T14:00:00-06:00" }, end: { dateTime: "2026-01-15T14:30:00-06:00" } } });
const plans = {
  "skill invalid fields": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-ok", label: "No description" })) + "\n",
  "skill invalid json": "Here is the skill.\n\n" + fence("skill", "{\"id\": \"fix-ok\", \"label\": \"Broken\",, }") + "\n",
  "skill still invalid": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-bad", label: "Still no description" })) + "\n",
  "skill no block back": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-prose", label: "No description" })) + "\n",
  "skill slow repair": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-slow", label: "No description" })) + "\n",
  "skill stop during repair": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-hang", label: "No description" })) + "\n",
  "persona objects list": "Here is the persona.\n\n" + fence("persona", JSON.stringify({ id: "wren", name: "Wren", voice: "Plain.", components: { skills: [{ id: "qa", note: "fix-ok" }] } })) + "\n",
  "memory invalid": "I can keep that.\n\n" + fence("memory", JSON.stringify({ path: "fix-ok.md" })) + "\n",
  "calendar invalid": "I can add that.\n\n" + fence("calendar", JSON.stringify({ resource: "event", data: { summary: "fix-ok" } })) + "\n",
  "two kinds": "Here are both.\n\n" + fence("skill", JSON.stringify({ id: "fix-ok", label: "No description" })) + "\n\n" + fence("memory", JSON.stringify({ path: "fix-ok.md" })) + "\n",
  "valid skill": "Here is the skill.\n\n" + fence("skill", validSkill) + "\n",
  "length cut": "Here is the skill.\n\n" + fence("skill", JSON.stringify({ id: "fix-ok", label: "No description" })) + "\n",
};
const answerFor = (text) => {
  if (text.includes("fix-bad")) return fence("skill", JSON.stringify({ id: "fix-bad", label: "Still no description" }));
  if (text.includes("fix-prose")) return "I am not able to fix that.";
  const out = [];
  if (text.includes("Kind: skill")) out.push(fence("skill", validSkill));
  if (text.includes("Kind: persona")) out.push(fence("persona", validPersona));
  if (text.includes("Kind: memory")) out.push(fence("memory", validMemory));
  if (text.includes("Kind: calendar")) out.push(fence("calendar", validCalendar));
  return out.join("\n\n");
};
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const system = messages.filter((m) => m.role === "system" || m.role === "developer").map(text).join("\n");
    const asked = (messages.filter((m) => m.role === "user").map(text).at(-1) || "").trim();
    const repair = system.startsWith("You correct proposal blocks");
    let reply, finish = "stop", delay = 0;
    if (repair) {
      reply = answerFor(asked);
      delay = asked.includes("fix-slow") ? 33000 : asked.includes("fix-hang") ? 15000 : 0;
      log({ at: "repair", user: asked, system: system.slice(0, 80) });
    } else {
      reply = plans[asked] || ("quick reply to: " + asked);
      if (asked === "length cut") finish = "length";
      log({ at: "chat", asked, system });
    }
    let closed = false;
    res.on("close", () => { if (!closed) log({ at: "cut", repair, hang: asked.includes("fix-hang"), asked: asked.slice(0, 60) }); closed = true; });
    setTimeout(() => {
      if (closed) return;
      if (body.stream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        const chunk = (delta, f) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: f }] }) + "\n\n";
        res.write(chunk({ role: "assistant", content: reply }, null));
        res.write(chunk({}, finish));
        res.end("data: [DONE]\n\n");
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: "c1", object: "chat.completion", created: 1, model: "m1", choices: [{ index: 0, message: { role: "assistant", content: reply }, finish_reason: finish }] }));
      }
      closed = true;
    }, delay);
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
import { DatabaseSync } from "node:sqlite";
const core = await import(process.cwd() + "/packages/mindstone-core/dist/index.js");
const { ApprovalStore } = core;
const failures = [];
class Unmet extends Error {}
const check = async (name, fn) => {
  try { await fn(); console.log("PASS " + name); } catch (error) { failures.push(name); console.log("FAIL " + name + ": " + (error instanceof Unmet ? "" : "CRASH ") + (error instanceof Error ? error.message : String(error))); }
};
const ok = (condition, message) => { if (!condition) throw new Unmet(message); };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const stubLog = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const repairCalls = (marker) => stubLog().filter((l) => l.at === "repair" && (marker === undefined || l.user.includes(marker)));
const request = (conversation, content, options = {}) => fetch(process.env.URL + "/v1/chat/completions", {
  method: "POST",
  headers: { "content-type": "application/json", "x-mindstone-user-id": options.user ?? "smoke-admin", "x-mindstone-user-role": options.role ?? "admin", "x-mindstone-conversation-id": conversation },
  body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content }], ...(options.stream ? { stream: true } : {}) }),
  signal: options.signal ?? AbortSignal.timeout(90000),
});
async function turn(conversation, question, options = {}) {
  const response = await request(conversation, question, options);
  const body = await response.json();
  ok(response.status === 200, "control: status " + response.status + " " + JSON.stringify(body).slice(0, 300));
  return body.choices[0].message.content;
}
async function readStream(response) {
  const reader = response.body.getReader(); const decoder = new TextDecoder();
  let buffered = "", text = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    buffered += decoder.decode(value, { stream: true });
    let at;
    while ((at = buffered.indexOf("\n\n")) >= 0) {
      const data = buffered.slice(0, at).replace(/^data: /, ""); buffered = buffered.slice(at + 2);
      if (data === "[DONE]") continue;
      try { const parsed = JSON.parse(data); const delta = parsed.choices?.[0]?.delta ?? {}; if (typeof delta.content === "string") text += delta.content; } catch {}
    }
  }
  return text;
}
function walk(dir, ext) { const files = []; const go = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) go(p); else if (p.endsWith(ext)) files.push(p); } }; go(dir); return files; }
function entries(conversation) {
  const out = [];
  for (const file of walk(process.env.TEMP_RUNTIME + "/mindstone", ".jsonl")) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
    if (typeof e.sessionKey === "string" && e.sessionKey.includes(conversation)) out.push(e);
  }
  return out;
}
const pendingFor = (conversation) => new ApprovalStore().pending().filter((action) => String(action.sessionKey ?? "").includes(conversation));
const repairEvents = (conversation) => entries(conversation).filter((e) => e.role === "event" && e.metadata?.event === "proposal_repair");
function repairUsage(conversation) {
  const file = path.join(process.env.TEMP_RUNTIME, "mindstone", "data", "usage", "usage.sqlite");
  const found = walk(process.env.TEMP_RUNTIME, "usage.sqlite")[0] ?? file;
  const db = new DatabaseSync(found, { readOnly: true });
  try { return db.prepare("SELECT purpose, session_key FROM usage_calls WHERE purpose = ?").all("proposal_repair").filter((row) => String(row.session_key ?? "").includes(conversation)); } finally { db.close(); }
}
const APPROVALS = core.CONSOLE_APPROVALS_NOTE;

for (const [kind, question, actionKind] of [["skill", "skill invalid fields", "skill_install"], ["persona", "persona objects list", "persona_create"], ["memory", "memory invalid", "memory_write"], ["calendar", "calendar invalid", "connector_mutation"]]) {
  await check(`a ${kind} block refused for what it holds is repaired in the same turn: the card, the approvals line, one repair call, proposal_repair usage and event`, async () => {
    const conversation = "conv-" + kind;
    const before = repairCalls().length;
    const reply = await turn(conversation, question);
    ok(repairCalls().length === before + 1, "not one repair call: " + (repairCalls().length - before));
    ok(pendingFor(conversation).some((action) => action.kind === actionKind), "no " + actionKind + " recorded: " + JSON.stringify(pendingFor(conversation).map((a) => a.kind)));
    ok(reply.endsWith(APPROVALS) && !/wasn.t saved/.test(reply), "the reply: " + JSON.stringify(reply));
    const events = repairEvents(conversation);
    ok(events.length === 1 && events[0].metadata.outcome === "repaired" && events[0].metadata.kinds.includes(kind), "the event: " + JSON.stringify(events.map((e) => e.metadata)));
    ok(repairUsage(conversation).length === 1, "not counted as proposal_repair usage: " + JSON.stringify(repairUsage(conversation)));
  });
}
await check("an unreadable skill block (broken JSON) is repaired: the card", async () => {
  const reply = await turn("conv-json", "skill invalid json");
  ok(pendingFor("conv-json").some((action) => action.kind === "skill_install") && reply.endsWith(APPROVALS), "not repaired: " + JSON.stringify(reply));
});
await check("a skill and a memory block refused in one reply: one repair call, two cards", async () => {
  const before = repairCalls().length;
  await turn("conv-two", "two kinds");
  ok(repairCalls().length === before + 1, "not one repair call: " + (repairCalls().length - before));
  const kinds = pendingFor("conv-two").map((action) => action.kind).sort();
  ok(kinds.includes("skill_install") && kinds.includes("memory_write"), "the cards: " + JSON.stringify(kinds));
});
await check("a repair that is still invalid: today's note, nothing recorded, exactly one repair call (the cap)", async () => {
  const before = repairCalls("fix-bad").length;
  const reply = await turn("conv-bad", "skill still invalid");
  ok(repairCalls("fix-bad").length === before + 1, "not exactly one repair call: " + (repairCalls("fix-bad").length - before));
  ok(reply.includes(core.SKILL_REFUSED_NOTE_START) && !reply.includes(APPROVALS), "not today's note: " + JSON.stringify(reply));
  ok(pendingFor("conv-bad").length === 0, "something was recorded");
  ok(repairEvents("conv-bad")[0]?.metadata.outcome === "still_invalid", "the event: " + JSON.stringify(repairEvents("conv-bad").map((e) => e.metadata)));
});
await check("the next turn after a still-invalid skill is told why (the skill feedback line)", async () => {
  await turn("conv-bad", "anything else?");
  const prompt = stubLog().filter((l) => l.at === "chat" && l.asked === "anything else?").at(-1)?.system ?? "";
  ok(prompt.includes("The skill proposal in your last reply wasn't saved") && prompt.includes("skill proposal dropped:"), "no feedback line in the next turn's prompt");
});
await check("a repair answer with no block: today's note, nothing recorded", async () => {
  const reply = await turn("conv-prose", "skill no block back");
  ok(reply.includes(core.SKILL_REFUSED_NOTE_START) && pendingFor("conv-prose").length === 0, "the reply: " + JSON.stringify(reply));
  ok(repairEvents("conv-prose")[0]?.metadata.outcome === "no_block", "the event: " + JSON.stringify(repairEvents("conv-prose").map((e) => e.metadata)));
});
await check("a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS (30 s): today's note when the cap runs out, nothing recorded", async () => {
  ok(core.PROPOSAL_REPAIR_TIMEOUT_MS === 30000, "control: the cap is " + core.PROPOSAL_REPAIR_TIMEOUT_MS);
  const started = Date.now();
  const reply = await turn("conv-slow", "skill slow repair");
  const took = Date.now() - started;
  ok(reply.includes(core.SKILL_REFUSED_NOTE_START) && pendingFor("conv-slow").length === 0, "the reply: " + JSON.stringify(reply));
  const event = repairEvents("conv-slow")[0]?.metadata;
  ok(event?.outcome === "failed" && event.ms >= 29000 && event.ms < 33000 && took < 33000, "not cut at the cap: took " + took + " ms, event " + JSON.stringify(event));
});
await check("no leakage: neither the stream nor the stored reply holds a block or the repair's text; the agent's session holds no repair turn", async () => {
  const streamed = await readStream(await request("conv-leak", "skill invalid fields", { stream: true }));
  const stored = entries("conv-leak").filter((e) => e.role === "assistant").at(-1)?.text ?? "";
  for (const [where, text] of [["stream", streamed], ["stored", stored]]) {
    ok(!/mindstone-[a-z]+-proposal/.test(text) && !text.includes("Refused because") && !text.includes("You correct proposal blocks"), where + ": " + JSON.stringify(text));
  }
  ok(streamed.endsWith(APPROVALS), "control: the stream didn't end with the approvals line: " + JSON.stringify(streamed));
  const sessions = walk(process.env.TEMP_RUNTIME, ".jsonl").filter((file) => !file.endsWith("stub.log")).map((file) => fs.readFileSync(file, "utf8"));
  ok(!sessions.some((text) => text.includes("You correct proposal blocks") || text.includes("Refused because")), "a session or transcript holds the repair's text");
});
await check("a stop during the repair: a stopped reply, nothing recorded", async () => {
  const stop = new AbortController();
  const response = await request("conv-stop", "skill stop during repair", { stream: true, signal: stop.signal });
  const reading = readStream(response).catch(() => "");
  const until = Date.now() + 10000;
  while (repairCalls("fix-hang").length === 0) { if (Date.now() > until) throw new Unmet("control: the repair never started"); await sleep(50); }
  await sleep(500);
  stop.abort();
  await reading;
  await sleep(1500);
  ok(pendingFor("conv-stop").length === 0, "something was recorded: " + JSON.stringify(pendingFor("conv-stop")));
  const stored = entries("conv-stop").filter((e) => e.role === "assistant");
  ok(stored.every((e) => e.metadata?.stopped === true), "a reply stored as finished: " + JSON.stringify(stored.map((e) => e.metadata)));
  // The repair shares the turn's abort signal: its call is cut when the client leaves, not left to run on.
  ok(stubLog().some((l) => l.at === "cut" && l.repair === true && l.hang === true), "the repair call kept running after the stop");
});
await check("no repair on a non-owner's turn (a memory block, which a non-owner's turn may still propose)", async () => {
  const before = repairCalls().length;
  await turn("conv-user", "memory invalid", { role: "user", user: "smoke-user" });
  ok(repairCalls().length === before && repairEvents("conv-user").length === 0, "a repair ran on a non-owner's turn");
});
await check("no repair on a reply cut at the length limit", async () => {
  const before = repairCalls().length;
  await turn("conv-length", "length cut");
  ok(repairCalls().length === before && repairEvents("conv-length").length === 0, "a repair ran on a length-cut reply");
});
await check("no repair when the block is valid (the normal path, unchanged)", async () => {
  const before = repairCalls().length;
  const reply = await turn("conv-valid", "valid skill");
  ok(repairCalls().length === before && repairEvents("conv-valid").length === 0, "a repair ran on a valid block");
  ok(pendingFor("conv-valid").some((action) => action.kind === "skill_install") && reply.endsWith(APPROVALS), "control: the valid block wasn't recorded");
});
await check("the instructions give each list field's exact shape with an example, at the code's caps", async () => {
  const prompt = stubLog().filter((l) => l.at === "chat").at(-1)?.system ?? "";
  ok(prompt.includes(`each a JSON array of up to ${core.SKILL_PROPOSAL_LIMITS.list} short strings`) && prompt.includes(core.PROPOSAL_SHAPES.skill.example), "the skill instructions: no list shape or example");
  ok(prompt.includes(`each hold up to ${core.PERSONA_COMPONENT_LIMITS.listed} ids as plain strings, never objects`), "the persona instructions: no list shape");
  // Without an install catalog too (the instructions' other form).
  ok(core.personaProposalInstructions().includes(`each hold up to ${core.PERSONA_COMPONENT_LIMITS.listed} ids as plain strings, never objects`), "the persona instructions without a catalog: no list shape");
});
await check("network proposals (offline): a refused block is a candidate only where the turn may propose one, and the rebuilt reply carries the repair", async () => {
  const reply = "Need a domain.\n\n```mindstone-network-proposal\n{\"domain\":\"*.example.com\",\"reason\":\"fetch\"}\n```";
  ok(core.proposalRepairCandidates(reply, { allowNetwork: false }).length === 0, "a candidate where network isn't allowed");
  const candidates = core.proposalRepairCandidates(reply, { allowNetwork: true });
  ok(candidates.length === 1 && candidates[0].kind === "network" && /wildcard/.test(candidates[0].error), "the candidate: " + JSON.stringify(candidates));
  const request = core.proposalRepairRequest(candidates);
  ok(request.user.includes("Kind: network") && request.user.includes("*.example.com") && !request.user.includes("Need a domain"), "the request carries more than the block: " + JSON.stringify(request.user));
  const rebuilt = core.replyWithRepairedBlocks(reply, candidates, new Map([["network", "{\"domain\":\"example.com\",\"reason\":\"fetch\"}"]]));
  const extracted = core.extractActionProposals(rebuilt);
  ok(extracted.egress?.domain === "example.com" && extracted.text === "Need a domain.", "the rebuilt reply: " + JSON.stringify(rebuilt));
});

if (failures.length) { console.log("Proposal repair smoke failed: " + failures.length + " check(s): " + failures.join("; ")); process.exit(1); }
console.log("Proposal repair smoke test passed.");
JS
