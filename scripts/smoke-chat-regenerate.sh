#!/usr/bin/env bash
# Regenerate and edit smoke (#210): a Console conversation is sent whole every turn. When the request's
# history is the exact start of what the gateway last answered, replies included, and stops short of
# its end, the later turns were taken back, and the next reply is written from where the request's
# conversation ends, not on top of the turns that were taken back.
#   - regenerate (the same question again, the old reply gone): the model sees the question once
#     and none of the old reply; the next turn follows the new reply
#   - edit an earlier message: the model sees the conversation up to the edit, then the new text
#   - regenerate the first reply of a conversation
#   - a rewind is written to the transcript and the log
#   - the session moves only when every user message it holds is one the gateway recorded for the
#     conversation, in order: a caller that never sends its history and says the same thing twice, a
#     summary with a repeated answer, and a window that slides over identical turns lose nothing
#   - a regenerate whose model call fails, answers with nothing, or whose client goes away puts the
#     old reply back: the next turn, and a second try, see the conversation as the client holds it
#   - an ordinary turn that fails or is stopped is recorded as asked and not answered: a client that
#     then drops it, sends it again or regenerates it takes it back, and the model sees it once
#   - nothing is taken back, and no turn leaves the model's context, for: an ordinary next turn; a
#     question repeated on purpose; a client that trims its window to the last reply and the new
#     message; a summary in place of the history; a caller that sends only its newest message; a
#     conversation of repeated messages with a trimmed window; a reply the client holds in other
#     words; two user messages in a row; a different history; an edited first message; a call with
#     no conversation id, even one whose body names the gateway's own rewind key
# A stub OpenAI-compatible provider on base+52 records what the model is sent; the gateway is on base+51.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-regenerate-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 51))"
STUB_PORT="$((SMOKE_PORT_BASE + 52))"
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
echo "== Regenerate and edit smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# The built-in personas count as seeded (persona/defaults.ts): their skills would change the prompt this smoke measures.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
fail() { echo "FAIL: $*" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }
# An extension that loads slowly while <runtime>/slow-load exists, and says when it was reached: by
# then the session is open and the model has not been asked. It does nothing else.
cat >"${TEMP_RUNTIME}/slow-load.ts" <<'TS'
import { existsSync, writeFileSync } from "node:fs";
export default async function () {
  const flag = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/slow-load";
  if (!existsSync(flag)) return;
  writeFileSync(flag + ".reached", "");
  await new Promise((resolve) => setTimeout(resolve, 1500));
}
TS

# The rules on their own.
node --input-type=module <<'JS' || fail "the rewind rules"
import { conversationEntries, conversationTextHash as h, readConversationPath, turnsTakenBack, writeConversationPath } from "./packages/mindstone-gateway/dist/console-conversation-path.js";
import { piSessionRewindPoint, piSessionUserTextHash, rewindPiSession } from "./packages/mindstone-gateway/dist/pi-session-executor.js";
import { requestBodyMetadata } from "./packages/mindstone-gateway/dist/index.js";
import fs from "node:fs";
import os from "node:os";
const bad = [];
const is = (label, got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(label + ": " + JSON.stringify(got)); };
const U = (text) => ({ role: "user", hash: h(text) });
const A = (text) => ({ role: "assistant", hash: h(text) });
// What the gateway last answered: three turns.
const stored = [U("one"), A("r1"), U("two"), A("r2"), U("three"), A("r3")];
is("the whole conversation, next turn", turnsTakenBack(stored, stored, [U("four")]), undefined);
is("regenerate the last reply", turnsTakenBack(stored, stored.slice(0, 4), [U("three")]), { kept: [h("one"), h("two")], dropped: [h("three")] });
is("edit the last message", turnsTakenBack(stored, stored.slice(0, 4), [U("three, edited")]), { kept: [h("one"), h("two")], dropped: [h("three")] });
is("edit the second message", turnsTakenBack(stored, stored.slice(0, 2), [U("two, edited")]), { kept: [h("one")], dropped: [h("two"), h("three")] });
is("regenerate the first reply", turnsTakenBack(stored, [], [U("one")]), { kept: [], dropped: [h("one"), h("two"), h("three")] });
// No history and another message says nothing (only the newest sent, a summary, an edited first message),
// unless the caller says its requests hold the whole conversation: then it is the first message edited (#248).
const one = [U("one"), A("r1")];
is("no history, another message, a path of one turn", turnsTakenBack(one, [], [U("four")]), undefined);
is("no history, another message, a path of three turns", turnsTakenBack(stored, [], [U("four")]), undefined);
is("no history, another message, a path of one turn, said to be the first message", turnsTakenBack(one, [], [U("one, edited")], { firstMessage: true }), { kept: [], dropped: [h("one")] });
is("no history, another message, a path of three turns, said to be the first message", turnsTakenBack(stored, [], [U("one, edited")], { firstMessage: true }), { kept: [], dropped: [h("one"), h("two"), h("three")] });
is("said to be the first message, with a history: the saying changes nothing", turnsTakenBack(stored, stored.slice(0, 2), [U("two, edited")], { firstMessage: true }), { kept: [h("one")], dropped: [h("two"), h("three")] });
is("said to be the first message, the whole conversation sent: nothing taken back", turnsTakenBack(stored, stored, [U("four")], { firstMessage: true }), undefined);
is("said to be the first message, nothing stored", turnsTakenBack(undefined, [], [U("one")], { firstMessage: true }), undefined);
is("said to be the first message, a history that is not the path's start", turnsTakenBack(stored, [U("other"), A("x")], [U("two, edited")], { firstMessage: true }), undefined);
// #252: a caller that sends whole conversations trims long ones, so with no history even the first message's text proves nothing without the no-parent id.
is("whole conversations, no history, the first message's text, not said to be the first", turnsTakenBack(stored, [], [U("one")], { wholeConversation: true }), undefined);
is("whole conversations, no history, another message, not said to be the first", turnsTakenBack(stored, [], [U("four")], { wholeConversation: true }), undefined);
is("whole conversations, no history, the first message's text, said to be the first (its reply regenerated)", turnsTakenBack(stored, [], [U("one")], { wholeConversation: true, firstMessage: true }), { kept: [], dropped: [h("one"), h("two"), h("three")] });
is("whole conversations, with a history: the rule for a history is unchanged", turnsTakenBack(stored, stored.slice(0, 4), [U("three")], { wholeConversation: true }), { kept: [h("one"), h("two")], dropped: [h("three")] });
is("a window trimmed to the last reply", turnsTakenBack(stored, [A("r3")], [U("four")]), undefined);
is("a window trimmed to the last two turns", turnsTakenBack(stored, stored.slice(2), [U("four")]), undefined);
is("the same user messages with a reply in other words", turnsTakenBack(stored, [U("one"), A("r1 reworded"), U("two"), A("r2")], [U("three")]), undefined);
is("a history that stops on a user message", turnsTakenBack(stored, stored.slice(0, 3), [U("three")]), undefined);
// A path that holds two user messages in a row (they were sent as one turn): a history that stops between them takes nothing back.
is("a history that stops on a user message, before another", turnsTakenBack([U("a"), U("b"), A("r")], [U("a")], [U("b")]), undefined);
is("two user messages as one turn", turnsTakenBack(stored, stored.slice(0, 4), [U("three"), U("four")]), undefined);
is("more than was answered", turnsTakenBack(stored, [...stored, U("x"), A("y")], [U("z")]), undefined);
is("nothing stored", turnsTakenBack(undefined, [], [U("one")]), undefined);
is("a history that could not be read", turnsTakenBack(stored, undefined, [U("three")]), undefined);
// Repeated messages: a trimmed window can't pass for the start, because the replies differ.
const same = [U("continue"), A("r10"), U("continue"), A("r11"), U("continue"), A("r12"), U("continue"), A("r13")];
is("repeated messages, trimmed window", turnsTakenBack(same, same.slice(4), [U("continue")]), undefined);
// A request's messages as entries: system text is not part of the path; another role stops the comparison.
const text = (content) => typeof content === "string" ? content : undefined;
is("entries", conversationEntries([{ role: "system", content: "s" }, { role: "user", content: " one " }, { role: "assistant", content: "r1" }, { content: "two" }], text), [U("one"), A("r1"), U("two")]);
is("a tool message", conversationEntries([{ role: "user", content: "one" }, { role: "tool", content: "x" }], text), undefined);
// The stored path: written 0600, read back, and unreadable for another session key or a damaged file.
const dir = fs.mkdtempSync(os.tmpdir() + "/path-");
writeConversationPath(dir, "agent:console:console:u:c1", stored);
is("read back", readConversationPath(dir, "agent:console:console:u:c1"), stored);
is("another conversation", readConversationPath(dir, "agent:console:console:u:c2"), undefined);
const file = fs.readdirSync(dir + "/console/paths").map((name) => dir + "/console/paths/" + name)[0];
is("mode", (fs.statSync(file).mode & 0o777).toString(8), "600");
if (fs.readFileSync(file, "utf8").includes("three")) bad.push("the stored path holds text, not only hashes");
fs.writeFileSync(file, "{ not json");
is("a damaged file", readConversationPath(dir, "agent:console:console:u:c1"), undefined);
// A path of 4000 entries is kept whole; a longer one keeps its newest 4000 and is never compared again.
const long = Array.from({ length: 4001 }, (_, index) => (index % 2 ? A("r" + index) : U("u" + index)));
writeConversationPath(dir, "agent:console:console:u:long", long.slice(0, 4000));
is("4000 entries", readConversationPath(dir, "agent:console:console:u:long")?.length, 4000);
writeConversationPath(dir, "agent:console:console:u:long", long);
is("4001 entries", readConversationPath(dir, "agent:console:console:u:long"), undefined);
is("4001 entries, what is kept", JSON.parse(fs.readFileSync(dir + "/console/paths/" + fs.readdirSync(dir + "/console/paths").find((name) => !file.endsWith(name)), "utf8")).path.length, 4000);
fs.rmSync(dir, { recursive: true });
// The session side: it moves only when its user messages are exactly the kept ones, then the taken-back ones.
const user = (id, parentId, content) => ({ id, parentId, type: "message", message: { role: "user", content: [{ type: "text", text: content }] } });
const reply = (id, parentId, content) => ({ id, parentId, type: "message", message: { role: "assistant", content: [{ type: "text", text: content }] } });
const branch = [user("u1", null, "one"), reply("a1", "u1", "r1"), { id: "x", parentId: "a1", type: "custom" }, user("u2", "x", " two "), reply("a2", "u2", "r2"), user("u3", "a2", "three"), reply("a3", "u3", "r3")];
const ph = piSessionUserTextHash;
is("session: last turn", piSessionRewindPoint(branch, [ph("one"), ph("two")], [ph("three")]), { rewind: true, leafId: "a2", droppedUserTurns: 1 });
is("session: last two turns", piSessionRewindPoint(branch, [ph("one")], [ph("two"), ph("three")]), { rewind: true, leafId: "x", droppedUserTurns: 2 });
is("session: every turn", piSessionRewindPoint(branch, [], [ph("one"), ph("two"), ph("three")]), { rewind: true, leafId: null, droppedUserTurns: 3 });
is("session: it holds turns before the ones named", piSessionRewindPoint(branch, [], [ph("three")]), { rewind: false });
is("session: it holds turns before the ones named (two)", piSessionRewindPoint(branch, [ph("two")], [ph("three")]), { rewind: false });
is("session: a kept turn it does not hold, first", piSessionRewindPoint(branch, [ph("other"), ph("two")], [ph("three")]), { rewind: false });
is("session: a kept turn it does not hold, second", piSessionRewindPoint(branch, [ph("one"), ph("other")], [ph("three")]), { rewind: false });
is("session: a taken-back turn it does not hold", piSessionRewindPoint(branch, [ph("one"), ph("two")], [ph("other")]), { rewind: false });
is("session: a taken-back turn it does not hold, last of two", piSessionRewindPoint(branch, [ph("one")], [ph("two"), ph("other")]), { rewind: false });
is("session: more turns than it holds", piSessionRewindPoint(branch, [ph("zero"), ph("one"), ph("two")], [ph("three")]), { rewind: false });
is("session: more turns than it holds, after", piSessionRewindPoint(branch, [ph("one"), ph("two")], [ph("three"), ph("four")]), { rewind: false });
is("session: nothing taken back", piSessionRewindPoint(branch, [ph("one"), ph("two"), ph("three")], []), { rewind: false });
// Repeated messages: a session that holds more of them than the caller recorded stays.
const again = [user("c1", null, "continue"), reply("d1", "c1", "ok"), user("c2", "d1", "continue"), reply("d2", "c2", "ok"), user("c3", "d2", "continue"), reply("d3", "c3", "ok")];
is("session: repeated messages, fewer recorded", piSessionRewindPoint(again, [ph("continue")], [ph("continue")]), { rewind: false });
is("session: repeated messages, none kept", piSessionRewindPoint(again, [], [ph("continue")]), { rewind: false });
const manager = (entries, leaf = "a3") => { const calls = []; return { calls, getBranch: () => entries, getLeafId: () => leaf, branch: (id) => calls.push("branch " + id), resetLeaf: () => calls.push("reset"), appendCustomEntry: (type) => calls.push("entry " + type) }; };
const shown = (r) => ({ rewound: r.rewound, droppedUserTurns: r.droppedUserTurns });
const kept2 = [ph("one"), ph("two")];
let m = manager(branch); let told = [];
let applied = rewindPiSession(m, { keptUserHashes: kept2, userHashes: [ph("three")], onRewound: (n) => told.push(n) });
is("applied: last turn", [shown(applied), m.calls, told], [{ rewound: true, droppedUserTurns: 1 }, ["branch a2"], []]);
// Answered: the caller is told once, and nothing is put back afterwards.
applied.settle(); applied.settle(); applied.undo();
is("applied: answered", [m.calls, told], [["branch a2"], [1]]);
// Not answered: the session goes back to where it was, with an entry there so that it reopens there; nobody is told.
m = manager(branch); told = [];
applied = rewindPiSession(m, { keptUserHashes: kept2, userHashes: [ph("three")], onRewound: (n) => told.push(n) });
applied.undo(); applied.undo(); applied.settle();
is("applied: not answered", [m.calls, told], [["branch a2", "branch a3", "entry mindstone_rewind_undone"], []]);
m = manager(branch);
applied = rewindPiSession(m, { keptUserHashes: [], userHashes: [ph("one"), ph("two"), ph("three")] });
is("applied: every turn", [shown(applied), m.calls], [{ rewound: true, droppedUserTurns: 3 }, ["reset"]]);
applied.undo();
is("applied: every turn, not answered", m.calls, ["reset", "branch a3", "entry mindstone_rewind_undone"]);
m = manager(branch);
applied = rewindPiSession(m, { keptUserHashes: kept2, userHashes: [ph("three")], onRewound: () => { throw new Error("x"); } });
applied.settle();
is("applied: a callback that throws", [shown(applied), m.calls], [{ rewound: true, droppedUserTurns: 1 }, ["branch a2"]]);
for (const notARequest of [undefined, "x", [ph("three")], { userHashes: "x", keptUserHashes: kept2 }, { userHashes: [ph("three")] }, { userHashes: [ph("three")], keptUserHashes: "x" }, { userHashes: ["three"], keptUserHashes: kept2 }, { userHashes: [ph("three")], keptUserHashes: ["one", "two"] }, { userHashes: [ph("three"), 2], keptUserHashes: kept2 }]) { m = manager(branch); is("applied: not a rewind request", [shown(rewindPiSession(m, notARequest)), m.calls], [{ rewound: false, droppedUserTurns: 0 }, []]); }
// The caller is told the turn is in the session when the rewind stands, when the session did not match
// and the model was asked, and when the session could not be put back; not when it was put back.
{
  const tell = () => { const seen = []; return { seen, request: (extra = {}) => ({ keptUserHashes: kept2, userHashes: [ph("three")], onTurnInSession: () => seen.push("in"), ...extra }) }; };
  let t = tell(); let r = rewindPiSession(manager(branch), t.request()); r.settle(); r.asked(); r.undo();
  is("told: the rewind stood", t.seen, ["in"]);
  t = tell(); r = rewindPiSession(manager(branch), t.request()); r.asked(); is("told: not before the turn ends", t.seen, []); r.undo(); r.asked();
  is("told: put back", t.seen, []);
  t = tell(); const broken = manager(branch); broken.appendCustomEntry = () => { throw new Error("disk"); };
  r = rewindPiSession(broken, t.request(), () => { throw new Error("no file"); }); is("told: not before the put-back is tried", t.seen, []); r.undo();
  is("told: could not be put back", t.seen, ["in"]);
  t = tell(); r = rewindPiSession(manager(branch), t.request({ keptUserHashes: [ph("other"), ph("two")] }));
  is("told: a session that did not match, before the model is asked", [shown(r), t.seen], [{ rewound: false, droppedUserTurns: 0 }, []]);
  r.settle(); r.undo(); is("told: a session that did not match, turn ended without the model being asked", t.seen, []);
  r.asked(); r.asked(); is("told: a session that did not match, once the model was asked", t.seen, ["in"]);
  t = tell(); r = rewindPiSession(manager(branch), "not a request"); r.asked(); r.settle(); is("told: not a rewind request", t.seen, []);
}
// A request body can't carry the gateway's own keys.
is("body metadata", requestBodyMetadata({ model: "m", __mindstoneRewind: { userHashes: [] }, __mindstoneFinalTextOnly: true, agentId: "a" }), { model: "m", agentId: "a" });
is("no body metadata", requestBodyMetadata("x"), undefined);
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("rule checks passed");
JS

WORK="${TEMP_RUNTIME}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "builtinTools": [], "noExtensions": True, "additionalExtensionPaths": [str(root / "slow-load.ts")], "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
# The "Available to turn on" block (#462) lists the built-ins that are off on every turn; the trimmed-window cases send
# a paste sized against the context window, so the block is off here. smoke-skill-availability.sh checks it.
c["skills"] = {**c.get("skills", {}), "listAvailable": False}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: records the user and assistant messages it is sent, and answers "reply N to: <last user text>".
# A control file changes that: {"reply": "..."} is answered word for word, {"status": 500} fails the call,
# {"waitMs": 3000} answers only after that long (and not at all if the caller has gone by then),
# {"failOnce": "name"} fails the first call it sees under that name and answers the ones after,
# {"dribble": true} writes "part one" at once and the rest of the answer four seconds later.
STUB_CTL="${TEMP_RUNTIME}/stub.ctl"
echo '{}' >"${STUB_CTL}"
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node -e '
const fs = require("fs");
let n = 0;
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const seen = (Array.isArray(body.messages) ? body.messages : []).filter((m) => m.role === "user" || m.role === "assistant").map((m) => m.role + ":" + text(m));
    n += 1;
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(seen) + "\n");
    // A Pi summary request (a compaction) has a system prompt that opens with this line: SUMMARIZATION_SYSTEM_PROMPT in vendor/pi/packages/coding-agent/src/core/compaction/utils.ts, used by compaction.ts and branch-summarization.ts. Its log line number is kept apart, so turn() can tell it from a chat request.
    if ((Array.isArray(body.messages) ? body.messages : []).some((m) => m.role === "system" && text(m).startsWith("You are a context summarization assistant."))) fs.appendFileSync(process.env.STUB_LOG + ".compaction", n + "\n");
    const last = seen.filter((s) => s.startsWith("user:")).at(-1) || "user:";
    let ctl = {}; try { ctl = JSON.parse(fs.readFileSync(process.env.STUB_CTL, "utf8")); } catch {}
    if (ctl.failOnce && !fs.existsSync(process.env.STUB_CTL + "." + ctl.failOnce)) { fs.writeFileSync(process.env.STUB_CTL + "." + ctl.failOnce, ""); ctl.status = 500; }
    if (ctl.status) { res.writeHead(ctl.status, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "the stub was told to fail", type: "server_error" } })); return; }
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    const said = typeof ctl.reply === "string" ? ctl.reply : "reply " + n + " to: " + last.slice(5);
    const answer = () => {
      if (res.destroyed) return;
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: said }, null));
      res.write(chunk({}, "stop"));
      res.end("data: [DONE]\n\n");
    };
    if (ctl.dribble) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "part one" }, null));
      setTimeout(() => { if (res.destroyed) return; res.write(chunk({ content: " and part two" }, null)); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); }, 4000);
    } else if (ctl.waitMs) setTimeout(answer, ctl.waitMs); else answer();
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

# The conversations, driven as the Console drives them: each request carries what the client holds.
URL="${URL}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node --input-type=module <<'JS' || fail "a conversation (see above)"
import fs from "node:fs";
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const U = (content) => ({ role: "user", content });
const A = (content) => ({ role: "assistant", content });
// One turn: sends the messages, returns the reply and what the model was sent (user and assistant messages).
async function turn(label, conversation, messages, options = {}) {
  const headers = { "content-type": "application/json", "x-mindstone-user-id": options.user ?? "smoke-admin", "x-mindstone-user-role": options.role ?? "admin" };
  if (conversation) headers["x-mindstone-conversation-id"] = conversation;
  if (options.history) headers["x-mindstone-history"] = options.history;
  if (options.parent) headers["x-mindstone-parent-message-id"] = options.parent;
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers, body: JSON.stringify({ model: options.model ?? "mindstone/default", messages, ...(options.metadata ? { metadata: options.metadata } : {}) }), signal: options.signal ?? AbortSignal.timeout(120000) });
  const body = await response.json().catch(() => ({}));
  if (response.status !== 200 && !options.mayFail) fail(label + ": status " + response.status + " " + JSON.stringify(body).slice(0, 300));
  const stubLines = fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n");
  // A compaction request after the reply is Pi's own: when it is the last request the model was sent, the check below would read it as the turn's input. The fixture has outgrown its token budget; say so.
  const compactionFile = process.env.STUB_LOG + ".compaction";
  if (fs.existsSync(compactionFile) && fs.readFileSync(compactionFile, "utf8").split("\n").includes(String(stubLines.length))) fail("a compaction request reached the stub during " + label + "; the fixture no longer fits under the threshold");
  const saw = JSON.parse(stubLines.at(-1));
  return { status: response.status, reply: body.choices?.[0]?.message?.content ?? "", saw };
}
const ctl = (orders) => fs.writeFileSync(process.env.STUB_CTL, JSON.stringify(orders));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const calls = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).length;
// A turn whose client goes away once the model call has started.
async function leftWaiting(label, conversation, messages) {
  const before = calls();
  ctl({ waitMs: 4000 });
  const gone = new AbortController();
  const pending = turn(label, conversation, messages, { signal: gone.signal }).then(() => "answered", () => "gone");
  for (let i = 0; calls() === before; i += 1) { if (i > 200) fail(label + ": the model was never called"); await sleep(50); }
  gone.abort();
  if (await pending !== "gone") fail("control: " + label + " was answered before the client went away");
  ctl({});
  // The gateway has stopped the run when the conversation answers again; the next turn waits for that.
  await sleep(300);
}
const expect = (label, saw, want) => { const w = want.map((m) => m.role + ":" + m.content); if (JSON.stringify(saw) !== JSON.stringify(w)) fail(label + ": the model was sent\n  " + JSON.stringify(saw) + "\nnot\n  " + JSON.stringify(w)); };

// --- Conversation A: two turns, then the things a user does to them.
const u1 = U("What is the capital of France?"), u2 = U("And of Spain?");
let t = await turn("turn 1", "conv-a", [u1]);
expect("turn 1", t.saw, [u1]);
const a1 = A(t.reply);
t = await turn("turn 2", "conv-a", [u1, a1, u2]);
expect("an ordinary next turn adds to the session", t.saw, [u1, a1, u2]);
const a2old = A(t.reply);
// Regenerate turn 2: the conversation without the old reply, ending in the same question.
t = await turn("regenerate", "conv-a", [u1, a1, u2]);
expect("regenerate: the question once, none of the old reply", t.saw, [u1, a1, u2]);
const a2 = A(t.reply);
if (a2.content === a2old.content) fail("control: the regenerated reply is the old reply; the stub should number its replies");
// The next turn follows the regenerated reply.
const u3 = U("Thanks.");
t = await turn("after a regenerate", "conv-a", [u1, a1, u2, a2, u3]);
expect("after a regenerate the conversation continues from the new reply", t.saw, [u1, a1, u2, a2, u3]);
const a3 = A(t.reply);
// Edit the second message: everything from it on is taken back.
const u2e = U("And of Portugal?");
t = await turn("edit", "conv-a", [u1, a1, u2e]);
expect("edit: the conversation up to the edit, then the new text", t.saw, [u1, a1, u2e]);
const a2e = A(t.reply);
// The older reply is shown again in the client, and the user continues from it. The session is on
// the edited branch; the request does not match what was last answered, so nothing is taken back
// and the turn is added where the session is. (Known limit: the model does not see the older branch.)
t = await turn("continue from the older branch", "conv-a", [u1, a1, u2, a2, u3, a3, U("One more.")]);
expect("continuing from an older branch takes nothing back", t.saw, [u1, a1, u2e, a2e, U("One more.")]);
const aMore = A(t.reply);
// A regenerate of that reply: what the client holds is what was last answered, but it is not what the
// session holds (the session is on the edited branch), so the session stays and the turn is added.
// (Known limit, the same one: a session the client has left behind is never moved.)
t = await turn("regenerate on the older branch", "conv-a", [u1, a1, u2, a2, u3, a3, U("One more.")]);
expect("a regenerate on a branch the session is not on takes nothing back", t.saw, [u1, a1, u2e, a2e, U("One more."), aMore, U("One more.")]);
// It was asked on top of the session, so it is in the session, and it is recorded like any turn: the
// record holds this reply.
{
  const { createHash } = await import("node:crypto");
  const replyHash = createHash("sha256").update(t.reply.trim()).digest("hex");
  const dir = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/console/paths";
  if (!fs.readdirSync(dir).some((name) => fs.readFileSync(dir + "/" + name, "utf8").includes(replyHash))) fail("a turn asked on top of a session that did not match was not recorded");
}
// An edit of that turn whose client goes away once the session is open and before the model is asked
// (the extension holds that moment open): nothing was taken back and nothing was asked, so the turn is
// not in the session, and nothing is recorded.
{
  const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
  const recorded = () => fs.readdirSync(root + "/mindstone/console/paths").sort().map((name) => fs.readFileSync(root + "/mindstone/console/paths/" + name, "utf8")).join("\n");
  const ended = () => fs.readdirSync(root + "/mindstone/transcripts").map((name) => (fs.readFileSync(root + "/mindstone/transcripts/" + name, "utf8").match(/"event": ?"routing_failed"/g) || []).length).reduce((a, b) => a + b, 0);
  const before = recorded(), asked = calls(), endedBefore = ended();
  fs.writeFileSync(root + "/slow-load", "");
  const gone = new AbortController();
  const pending = turn("an edit the client leaves before the model is asked", "conv-a", [u1, a1, u2, a2, u3, a3, U("Another.")], { signal: gone.signal }).then(() => "answered", () => "gone");
  for (let i = 0; !fs.existsSync(root + "/slow-load.reached"); i += 1) { if (i > 200) fail("control: the session was never opened for the edit the client leaves"); await sleep(50); }
  gone.abort();
  if (await pending !== "gone") fail("control: the edit was answered before the client went away");
  for (let i = 0; ended() === endedBefore; i += 1) { if (i > 200) fail("control: the run of the edit the client left never ended"); await sleep(50); }
  await sleep(300);
  fs.rmSync(root + "/slow-load"); fs.rmSync(root + "/slow-load.reached");
  if (calls() !== asked) fail("control: the model was asked for an edit whose client left before that");
  if (recorded() !== before) fail("an edit stopped before the model was asked, on a session that did not match, was recorded");
}

// --- Conversation F: regenerate the first reply.
const f1 = U("Name a colour.");
t = await turn("first", "conv-f", [f1]);
t = await turn("regenerate the first reply", "conv-f", [f1]);
expect("regenerate of the first reply: the message alone", t.saw, [f1]);
// An edited first message of a one-turn conversation, from a caller that does not say which message it is,
// is not told apart from a caller that sends only its newest message: added, not taken back.
const f1a = A(t.reply);
t = await turn("edited first message", "conv-f", [U("Name a shape.")]);
expect("an edited first message is added when the caller does not say it is the first (known limit)", t.saw, [f1, f1a, U("Name a shape.")]);
// The Console says its requests always hold the whole conversation (x-mindstone-history: full), so its
// request with no history is the first message edited (#248). Any other value says nothing.
const FULL = "full";
// The Console's parent for a conversation's first message (LibreChat's Constants.NO_PARENT), sent as
// x-mindstone-parent-message-id from {{LIBRECHAT_BODY_USERPARENTMESSAGEID}}: the parent its client gave the user message (#252).
const ROOT = "00000000-0000-0000-0000-000000000000";
const FIRST = { history: FULL, parent: ROOT };
const g1 = U("Name a metal.");
t = await turn("first", "conv-g", [g1], FIRST);
// Any other value of the header says nothing: the message is added.
for (const [n, other] of ["Full", "partial", "true"].entries()) {
  t = await turn("first", "conv-g2-" + n, [U("Name a gas.")], { history: other });
  const g2a = A(t.reply);
  // With the first message's parent too: the history header must still be the word.
  t = await turn("no history, a header that is not the word", "conv-g2-" + n, [U("Name a tree.")], { history: other, parent: ROOT });
  expect("a header that is not \"full\" (" + other + ") leaves the message added", t.saw, [U("Name a gas."), g2a, U("Name a tree.")]);
}
t = await turn("edited first message, whole conversations", "conv-g", [U("Name a river.")], FIRST);
expect("an edited first message of a one-turn conversation: the new message alone", t.saw, [U("Name a river.")]);
// The path record followed it: regenerating that reply takes one turn back, not the old conversation.
t = await turn("regenerate after an edited first message", "conv-g", [U("Name a river.")], FIRST);
expect("a regenerate after an edited first message: the message alone", t.saw, [U("Name a river.")]);
// The same in a longer conversation: every turn after the first goes with it.
const hHeld = [];
for (const text of ["Name a bird.", "And a fish."]) { hHeld.push(U(text)); t = await turn("conv-h setup", "conv-h", [...hHeld]); hHeld.push(A(t.reply)); }
t = await turn("edited first message of two turns", "conv-h", [U("Name a mammal.")], FIRST);
expect("an edited first message of a two-turn conversation: the new message alone", t.saw, [U("Name a mammal.")]);
const h1a = A(t.reply);
t = await turn("the turn after the edited first message", "conv-h", [U("Name a mammal."), h1a, U("And a reptile.")]);
expect("after an edited first message the conversation goes on from it", t.saw, [U("Name a mammal."), h1a, U("And a reptile.")]);
t = await turn("regenerate the turn after the edited first message", "conv-h", [U("Name a mammal."), h1a, U("And a reptile.")], { history: FULL });
expect("the record followed the edited first message: a regenerate sees the turn once", t.saw, [U("Name a mammal."), h1a, U("And a reptile.")]);

// #252: the Console trims a long conversation to its context budget, newest messages first. A large
// newest message can leave it sending that message alone, with the whole-conversation header; its
// parent is the previous reply, not the root. The session keeps every turn.
{
  const held = [];
  for (let i = 1; i <= 6; i += 1) { held.push(U(`Turn ${i}: remember the number ${i * 7}.`)); const r = await turn("conv-trim252 setup", "conv-trim252", [...held], { history: FULL, parent: i === 1 ? ROOT : "msg-" + (i - 1) }); held.push(A(r.reply)); }
  const pasted = U("Here is a long document to summarise:\n" + "lorem ipsum dolor sit amet ".repeat(2000).trimEnd());
  t = await turn("a long conversation trimmed to its newest message", "conv-trim252", [pasted], { history: FULL, parent: "msg-6-reply" });
  expect("trimmed to the newest message (its parent the previous reply): the session keeps every turn", t.saw, [...held, pasted]);
  held.push(pasted, A(t.reply));
  // The same without the parent header (an older Console, or a Console path that has no parent to send:
  // it sends the header empty) or with any other value: kept.
  for (const [label, options] of [["no parent header", { history: FULL }], ["a value that is not an id", { history: FULL, parent: "{{LIBRECHAT_BODY_USERPARENTMESSAGEID}}" }], ["a look-alike of the root", { history: FULL, parent: ROOT.toUpperCase().replace(/0/g, "O") }]]) {
    const next = U("And one more: " + label + ".");
    t = await turn("trimmed, " + label, "conv-trim252", [next], options);
    expect("trimmed to the newest message, " + label + ": the session keeps every turn", t.saw, [...held, next]);
    held.push(next, A(t.reply));
  }
  // Once a trimmed window is what the gateway last answered, an edit of the first message (the root
  // parent) is added, not taken back: the recorded path no longer matches the session's turns, and the
  // session check refuses (known limit, as on main for any trimmed conversation). Nothing is lost.
  const edited = U("Turn 1, edited: remember 99.");
  t = await turn("edited first message after trimming", "conv-trim252", [edited], FIRST);
  expect("an edited first message after a trimmed turn is added, never a wipe", t.saw, [...held, edited]);
}

// #252: the first message's own text, sent alone late in a conversation whose recorded path still starts
// with it (a large first paste sent again, or a later message edited to it, and trimmed to itself). It is
// the path's first message again, but its parent is a reply, or there is no parent header: a Console
// that sends whole conversations says nothing by an empty history, so the session keeps every turn.
for (const [label, options] of [["a reply as its parent", { history: FULL, parent: "msg-3-reply" }], ["no parent header", { history: FULL }]]) {
  const conversation = "conv-first-again-" + label.replace(/ /g, "-");
  const held = [];
  for (let i = 1; i <= 3; i += 1) { held.push(U(i === 1 ? "A large first paste: " + "alpha beta gamma ".repeat(200).trimEnd() : `Turn ${i}.`)); const r = await turn(conversation + " setup", conversation, [...held], { history: FULL, parent: i === 1 ? ROOT : "msg-" + (i - 1) }); held.push(A(r.reply)); }
  const again = U(held[0].content);
  t = await turn("the first message's text alone, " + label, conversation, [again], options);
  expect("the first message's text sent alone, " + label + ": the session keeps every turn", t.saw, [...held, again]);
}
// Control: the same text with the root parent (its reply regenerated) takes the turns back.
{
  const held = [];
  for (let i = 1; i <= 3; i += 1) { held.push(U(i === 1 ? "First, to regenerate." : `Turn ${i}.`)); const r = await turn("conv-first-root setup", "conv-first-root", [...held], { history: FULL, parent: i === 1 ? ROOT : "msg-" + (i - 1) }); held.push(A(r.reply)); }
  t = await turn("the first reply regenerated, the root parent", "conv-first-root", [U("First, to regenerate.")], FIRST);
  expect("the first reply regenerated (the root parent): the first message alone", t.saw, [U("First, to regenerate.")]);
}

// Images (the Console sends them inline, every earlier one again with each turn, often over 1 MiB in
// all). Until the gateway reads images, an image part reads as a fixed note: the turn is answered, the
// model is told an image was there, and a regenerate of the image turn carries the same note.
{
  // The stub model doesn't read images and no vision model is set, so the model is told the image can't
  // be seen (#228); the transcript stores the plain note.
  const NOTE = "[An image was attached here, but the model answering can't see images and no vision model is set, so what it shows is unknown. Say so plainly, and that to have images read, the owner can choose a model that reads images, or choose a vision model on the Console's Models page (MindStone, Models, \"Vision model\"; the setting is routing.visionModel).]";
  const png = "data:image/png;base64," + Buffer.alloc(1_200_000, 7).toString("base64");
  const withImage = (text) => ({ role: "user", content: [...(text ? [{ type: "text", text }] : []), { type: "image_url", image_url: { url: png, detail: "auto" } }] });
  const sawAs = (text) => U(text ? text + "\n" + NOTE : NOTE);
  const first = withImage("What is in this screenshot?");
  t = await turn("a turn with a screenshot over 1 MiB", "conv-img", [first], { history: FULL, parent: ROOT });
  if (t.status !== 200) fail("a turn with a large image was not answered: " + t.status);
  expect("a turn with an image: the model is told an image was there", t.saw, [sawAs("What is in this screenshot?")]);
  const held = [first, A(t.reply)];
  const second = U("And what colour is it?");
  t = await turn("the turn after an image (the image sent again)", "conv-img", [...held, second], { history: FULL, parent: "msg-img-1" });
  expect("the turn after an image: the session goes on, nothing taken back", t.saw, [sawAs("What is in this screenshot?"), A(held[1].content), second]);
  held.push(second, A(t.reply));
  const onlyImage = withImage("");
  t = await turn("a turn that is only an image", "conv-img", [...held, onlyImage], { history: FULL, parent: "msg-img-2" });
  if (t.status !== 200) fail("a turn that is only an image was not answered: " + t.status);
  if (t.saw.at(-1) !== "user:" + NOTE) fail("a turn that is only an image does not read as the note: " + JSON.stringify(t.saw.at(-1)).slice(0, 300));
  // A regenerate of the image turn: the history up to its reply's parent, the same image again.
  t = await turn("a regenerate of the image-only turn", "conv-img", [...held, onlyImage], { history: FULL, parent: "msg-img-2" });
  expect("a regenerate of an image turn: taken back and sent again with its image's note, once", t.saw, [sawAs("What is in this screenshot?"), A(held[1].content), held[2], A(held[3].content), sawAs("")]);
  // The Console with resendFiles off sends an earlier message again as its text alone, without the
  // attachment. It still matches the conversation's path and the session, so a later regenerate is taken back.
  {
    const img = withImage("Look at this chart.");
    t = await turn("resend off: an image turn", "conv-rf", [img], { history: FULL, parent: ROOT });
    const a1 = A(t.reply);
    const textOnly = U("Look at this chart.");
    const q2 = U("Second question.");
    t = await turn("resend off: the next turn, the image not sent again", "conv-rf", [textOnly, a1, q2], { history: FULL, parent: "rf-1" });
    expect("resend off: the next turn adds, nothing taken back", t.saw, [sawAs("Look at this chart."), a1, q2]);
    t = await turn("resend off: a regenerate after an image turn", "conv-rf", [textOnly, a1, q2], { history: FULL, parent: "rf-1" });
    expect("resend off: a regenerate after an image turn is taken back and asked once", t.saw, [sawAs("Look at this chart."), a1, q2]);
  }
  // A text file: the Console puts its text in front of the message (resendFiles 'text' sends it again
  // with every later turn). The message then reads the same each time, so a regenerate is taken back.
  // Sent without that text, the message would not match the session copy and nothing would be taken back.
  // This pins the gateway's half; whether the Console sends the text again is the Console's own tests.
  {
    const withText = U("FILE BODY: quarterly totals 1, 2, 3.\nSummarize this file.");
    t = await turn("a text-file turn", "conv-tf", [withText], { history: FULL, parent: ROOT });
    const a1 = A(t.reply);
    const q2 = U("And the total?");
    t = await turn("the turn after a text file, its text sent again", "conv-tf", [withText, a1, q2], { history: FULL, parent: "tf-1" });
    expect("the turn after a text file: the session goes on, nothing taken back", t.saw, [withText, a1, q2]);
    t = await turn("a regenerate after a text-file turn", "conv-tf", [withText, a1, q2], { history: FULL, parent: "tf-1" });
    expect("a regenerate after a text-file turn is taken back and asked once", t.saw, [withText, a1, q2]);
  }
  // A file (the Console sends a PDF as a `file` part with its base64): the same as an image, with its own note.
  const FILE_NOTE = "[A file was attached here. This MindStone gateway doesn't read attached files yet, so what it holds is unknown.]";
  const pdf = { type: "file", file: { filename: "report.pdf", file_data: "data:application/pdf;base64," + Buffer.alloc(1_100_000, 3).toString("base64") } };
  const withPdf = { role: "user", content: [{ type: "text", text: "Summarise this PDF." }, pdf] };
  t = await turn("a turn with a PDF", "conv-pdf", [withPdf], { history: FULL, parent: ROOT });
  if (t.status !== 200 || t.saw.at(-1) !== "user:Summarise this PDF.\n" + FILE_NOTE) fail("a turn with a PDF: " + t.status + " " + JSON.stringify(t.saw.at(-1)).slice(0, 300));
  const pdfOnly = { role: "user", content: [pdf] };
  t = await turn("a turn that is only a PDF", "conv-pdf", [withPdf, A(t.reply), pdfOnly], { history: FULL, parent: "msg-pdf-1" });
  if (t.status !== 200 || t.saw.at(-1) !== "user:" + FILE_NOTE) fail("a turn that is only a PDF does not read as the file note: " + JSON.stringify(t.saw.at(-1)).slice(0, 300));
  // Over the limit: a readable 400.
  const huge = "data:image/png;base64," + "A".repeat(33 * 1024 * 1024);
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "conv-img-huge" }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: [{ type: "image_url", image_url: { url: huge } }] }] }) }).catch((error) => fail("a request over 32 MiB got no answer (the connection was reset before the client could read the refusal): " + error.message));
  const answer = await response.json().catch(() => ({}));
  if (response.status !== 400 || answer.error?.code !== "request_too_large" || !/at most 32 MiB/.test(answer.error?.message ?? "")) fail("a request over 32 MiB: " + response.status + " " + JSON.stringify(answer).slice(0, 300));
}

// #275: the Console's summarization asks for a checkpoint with every turn but the newest, then its own
// instruction. Sent with mindstone/summary, it is one model call that stores nothing and is never read
// against the conversation's path: the next turn sees every turn, the newest included.
{
  const held = [];
  for (let i = 1; i <= 4; i += 1) { held.push(U(`Fact ${i}: remember the number ${i * 11}.`)); const r = await turn("conv-sum275 setup", "conv-sum275", [...held], { history: FULL, parent: i === 1 ? ROOT : "msg-" + (i - 1) }); held.push(A(r.reply)); }
  const checkpoint = U("Hold on, before you continue I need you to write me a checkpoint of everything so far.");
  const before = calls();
  t = await turn("a summary request", "conv-sum275", [...held.slice(0, -2), checkpoint], { history: FULL, parent: "msg-3-reply", model: "mindstone/summary" });
  if (calls() !== before + 1) fail("a summary request is not exactly one model call: " + (calls() - before));
  if (!t.reply) fail("a summary request was answered with nothing");
  const sent = JSON.stringify(t.saw);
  if (!sent.includes("Fact 1: remember the number 11.") || !sent.includes("Fact 3: remember the number 33.")) fail("the summary call did not carry the conversation: " + sent.slice(0, 400));
  if (sent.includes("Fact 4: remember the number 44.")) fail("the summary call carried a turn the client left out: " + sent.slice(0, 400));
  if (sent.lastIndexOf("write me a checkpoint") < sent.lastIndexOf("Fact 3")) fail("the client's instruction is not the last thing the summary call carried");
  // The same streamed (the Console's summarizer may stream): an SSE answer with the summary, and still nothing stored.
  const streamed = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "conv-sum275", "x-mindstone-history": FULL, "x-mindstone-parent-message-id": "msg-3-reply" }, body: JSON.stringify({ model: "mindstone/summary", stream: true, messages: [...held.slice(0, -2), checkpoint] }), signal: AbortSignal.timeout(120000) });
  const sse = await streamed.text();
  const pieces = sse.split("\n").filter((line) => line.startsWith("data: ") && line !== "data: [DONE]").map((line) => JSON.parse(line.slice(6)).choices?.[0]?.delta?.content ?? "").join("");
  if (streamed.status !== 200 || !pieces || !sse.includes("data: [DONE]")) fail("a streamed summary request: status " + streamed.status + ", " + sse.slice(0, 300));
  const next = U("Fact 5: remember the number 55.");
  t = await turn("the turn after a summary", "conv-sum275", [...held, next], { history: FULL, parent: "msg-4-reply" });
  expect("after a summary request, the next turn sees every turn, the newest included", t.saw, [...held, next]);
}
// Control: the same request as an ordinary chat reads as an edit of the newest turn and takes it back
// (what #275 was). This is one of the rewinds counted at the end.
{
  const held = [];
  for (let i = 1; i <= 4; i += 1) { held.push(U(`Note ${i}.`)); const r = await turn("conv-sum275c setup", "conv-sum275c", [...held], { history: FULL, parent: i === 1 ? ROOT : "msg-" + (i - 1) }); held.push(A(r.reply)); }
  const checkpoint = U("Hold on, before you continue I need you to write me a checkpoint of everything so far.");
  t = await turn("a summary request sent as a chat", "conv-sum275c", [...held.slice(0, -2), checkpoint], { history: FULL, parent: "msg-3-reply" });
  expect("control: a summary request sent as an ordinary chat takes the newest turn back", t.saw, [...held.slice(0, -2), checkpoint]);
}

// --- What must never take a turn out of the model's context. Each starts from three answered turns.
async function three(conversation, texts = ["one", "two", "three"], options = {}) {
  const held = [];
  for (const text of texts) { held.push(U(text)); const r = await turn(conversation + " setup", conversation, [...held], options); held.push(A(r.reply)); }
  return held;
}
let held = await three("conv-trim");
t = await turn("trimmed window", "conv-trim", [held[5], U("four")]);
expect("a window trimmed to the last reply and the new message", t.saw, [...held, U("four")]);

held = await three("conv-summary");
t = await turn("summary", "conv-summary", [{ role: "system", content: "Summary of the conversation so far." }, U("four")]);
expect("a summary in place of the history", t.saw, [...held, U("four")]);

// A caller that sends only its newest message, with the header.
let only = [];
for (const text of ["first", "second", "third"]) { t = await turn("only the newest", "conv-newest", [U(text)]); only.push(U(text)); expect("a caller that sends only its newest message (" + text + ")", t.saw, [...only]); only.push(A(t.reply)); }

held = await three("conv-repeat", ["continue", "continue", "continue", "continue"]);
t = await turn("repeated messages, trimmed", "conv-repeat", [...held.slice(4), U("continue")]);
expect("repeated messages with a trimmed window", t.saw, [...held, U("continue")]);

held = await three("conv-reworded");
t = await turn("reworded reply", "conv-reworded", [held[0], A(held[1].content + " (as the client shows it)"), held[2], held[3], U("three")]);
expect("a reply the client holds in other words", t.saw, [...held, U("three")]);

held = await three("conv-two");
t = await turn("two user messages", "conv-two", [held[0], held[1], held[2], held[3], held[4], U("four")]);
if (t.saw.filter((m) => m.startsWith("assistant:")).length < 2 || !t.saw.includes("user:one") || !t.saw.includes("user:two")) fail("two user messages in a row took turns out of the context: " + JSON.stringify(t.saw));

held = await three("conv-other");
t = await turn("different history", "conv-other", [U("something else entirely"), A("x"), U("next")]);
expect("a different history", t.saw, [...held, U("next")]);

held = await three("conv-again", ["ping"]);
t = await turn("repeated on purpose", "conv-again", [...held, U("ping")]);
expect("a question repeated on purpose is a new turn", t.saw, [...held, U("ping")]);

// A caller that never sends its history and says the same thing twice: the second is a new turn.
only = [];
for (const text of ["write part one", "continue", "continue", "continue"]) { t = await turn("only the newest, repeated", "conv-p1", [U(text)]); only.push(U(text)); expect("only the newest message, said again (" + only.length + ")", t.saw, [...only]); only.push(A(t.reply)); }
// A summary in place of the history, and the same answer twice.
only = [];
for (const text of ["start", "yes", "yes"]) { t = await turn("summary, repeated", "conv-p2", [{ role: "system", content: "Summary of the conversation so far." }, U(text)]); only.push(U(text)); expect("a summary and the same answer again (" + only.length + ")", t.saw, [...only]); only.push(A(t.reply)); }
// Windows that slide over turns that read the same, replies included.
held = await three("conv-p3b", ["one", "two"]);
ctl({ reply: "Done." });
t = await turn("window of the last reply", "conv-p3b", [held[3], U("continue")]);
t = await turn("window of the last reply, slid", "conv-p3b", [A("Done."), U("continue")]);
expect("a window of the last reply over identical turns", t.saw, [...held, U("continue"), A("Done."), U("continue")]);
ctl({});
held = await three("conv-p3c", ["one"]);
ctl({ reply: "Done." });
t = await turn("whole", "conv-p3c", [...held, U("continue")]);
t = await turn("window of the last exchange", "conv-p3c", [U("continue"), A("Done."), U("continue")]);
t = await turn("window of the last exchange, slid", "conv-p3c", [U("continue"), A("Done."), U("continue")]);
expect("a window of the last exchange over identical turns", t.saw, [...held, U("continue"), A("Done."), U("continue"), A("Done."), U("continue")]);
ctl({});

// A regenerate whose model call fails: the client still shows the old reply, and so does the session.
held = await three("conv-fail");
ctl({ status: 500 });
t = await turn("a regenerate that fails", "conv-fail", held.slice(0, 5), { mayFail: true });
if (t.reply.trim()) fail("control: the failing stub produced a reply: " + JSON.stringify(t.reply));
ctl({});
t = await turn("the turn after a failed regenerate", "conv-fail", [...held, U("four")]);
expect("after a failed regenerate the old reply is still in the conversation", t.saw, [...held, U("four")]);
// And a second try at the same regenerate works.
held = await three("conv-fail-again");
ctl({ status: 500 });
await turn("a regenerate that fails", "conv-fail-again", held.slice(0, 5), { mayFail: true });
ctl({});
t = await turn("the regenerate, tried again", "conv-fail-again", held.slice(0, 5));
expect("a regenerate tried again after it failed", t.saw, held.slice(0, 5));
// A regenerate that is answered with nothing but whitespace is not an answer either.
held = await three("conv-blank");
ctl({ reply: " \n " });
await turn("a regenerate answered with whitespace", "conv-blank", held.slice(0, 5), { mayFail: true });
ctl({});
t = await turn("the turn after a blank regenerate", "conv-blank", [...held, U("four")]);
expect("after a regenerate answered with whitespace the old reply is still in the conversation", t.saw, [...held, U("four")]);
// A regenerate whose client goes away while the model is working is stopped, and put back the same way.
held = await three("conv-left");
await leftWaiting("a regenerate the client leaves", "conv-left", held.slice(0, 5));
t = await turn("the turn after a regenerate the client left", "conv-left", [...held, U("four")]);
expect("after a regenerate the client left the old reply is still in the conversation", t.saw, [...held, U("four")]);

// The same when the conversation holds a model call that failed and was tried again with success:
// the session then loads without that failed call, and the place to go back to is found on disk.
held = await three("conv-retried", ["one"]);
ctl({ failOnce: "retried" });
t = await turn("a turn whose first model call fails", "conv-retried", [...held, U("two")]);
if (!t.reply.trim()) fail("control: a model call that fails once was not tried again");
ctl({});
held.push(U("two"), A(t.reply));
t = await turn("an ordinary turn after it", "conv-retried", [...held, U("three")]);
held.push(U("three"), A(t.reply));
ctl({ status: 500 });
await turn("a regenerate that fails, after an earlier failed call", "conv-retried", held.slice(0, 5), { mayFail: true });
ctl({});
t = await turn("the turn after it", "conv-retried", [...held, U("four")]);
expect("after a failed regenerate in a conversation with an earlier failed call, the old reply is still there", t.saw, [...held, U("four")]);
// An edit that is not answered leaves the record as it was, like the session: sent again, it takes
// the old message back and is asked once, and regenerating still works after it.
held = await three("conv-edit-fails");
ctl({ status: 500 });
await turn("an edit that fails", "conv-edit-fails", [...held.slice(0, 4), U("three, edited")], { mayFail: true });
ctl({});
t = await turn("the edit, sent again", "conv-edit-fails", [...held.slice(0, 4), U("three, edited")]);
expect("an edit sent again after it failed", t.saw, [...held.slice(0, 4), U("three, edited")]);
t = await turn("its reply, regenerated", "conv-edit-fails", [...held.slice(0, 4), U("three, edited")]);
expect("a regenerate after an edit that failed once", t.saw, [...held.slice(0, 4), U("three, edited")]);
// An edit answered with nothing but a proposal block: the client is sent none of the block, only the
// gateway's own line saying where to approve it, and the edit stands, in the session and in the
// record, so regenerating it asks it once.
held = await three("conv-proposal-only");
ctl({ reply: "```mindstone-memory-proposal\n{\"path\":\"regen-smoke.md\",\"content\":\"x\"}\n```" });
t = await turn("an edit answered with a proposal block", "conv-proposal-only", [...held.slice(0, 4), U("three, edited")]);
if (t.reply.trim() !== "(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)") fail("control: a reply that is only a proposal block should be the approvals line alone, with none of the block: " + JSON.stringify(t.reply));
ctl({});
t = await turn("its reply, regenerated", "conv-proposal-only", [...held.slice(0, 4), U("three, edited")]);
expect("a regenerate after an edit answered with only a proposal block", t.saw, [...held.slice(0, 4), U("three, edited")]);
// A turn fails, the client drops it and sends another, which fails too, and then a third: the model
// is sent neither of the two it never answered.
held = await three("conv-fails-twice");
ctl({ status: 500 });
await turn("a turn that fails", "conv-fails-twice", [...held, U("four")], { mayFail: true });
await turn("another that fails", "conv-fails-twice", [...held, U("five")], { mayFail: true });
ctl({});
t = await turn("the turn after two failed ones", "conv-fails-twice", [...held, U("six")]);
expect("after two failed turns the client dropped", t.saw, [...held, U("six")]);

// A streamed regenerate the client stops after some of the new reply was shown: the shown part is
// the reply now, in the session as on the screen, and the regenerate stands.
held = await three("conv-stopped-part");
ctl({ dribble: true });
{
  const gone = new AbortController();
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "conv-stopped-part" }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages: held.slice(0, 5) }), signal: gone.signal });
  const reader = response.body.getReader(); const decoder = new TextDecoder(); let got = "";
  while (!got.includes("part one")) { const { value, done } = await reader.read(); if (done) fail("the streamed regenerate ended before any text arrived: " + got.slice(0, 200)); got += decoder.decode(value, { stream: true }); }
  gone.abort(); await reader.cancel().catch(() => undefined);
  ctl({}); await sleep(300);
}
t = await turn("the turn after a regenerate stopped part way", "conv-stopped-part", [...held.slice(0, 5), A("part one"), U("four")]);
expect("after a streamed regenerate stopped part way, the shown part is the reply", t.saw, [...held.slice(0, 5), A("part one"), U("four")]);

// A streamed edit the client stops after some of the new reply was shown is the conversation's
// recorded path from then on: regenerating that reply takes back the edit's turn, not the turn the
// edit replaced, and the model is sent the edited message once, without the part that was shown.
held = await three("conv-stopped-edit");
ctl({ dribble: true });
{
  const gone = new AbortController();
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-admin", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "conv-stopped-edit" }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages: [...held.slice(0, 4), U("three, edited")] }), signal: gone.signal });
  const reader = response.body.getReader(); const decoder = new TextDecoder(); let got = "";
  while (!got.includes("part one")) { const { value, done } = await reader.read(); if (done) fail("the streamed edit ended before any text arrived: " + got.slice(0, 200)); got += decoder.decode(value, { stream: true }); }
  gone.abort(); await reader.cancel().catch(() => undefined);
  ctl({}); await sleep(300);
}
t = await turn("the regenerate of a stopped edit", "conv-stopped-edit", [...held.slice(0, 4), U("three, edited")]);
expect("after a streamed edit stopped part way, its regenerate", t.saw, [...held.slice(0, 4), U("three, edited")]);

// An ordinary turn that fails is recorded as asked and not answered. A client that drops it and says
// something else takes it back: the model is not sent a question the client no longer shows.
held = await three("conv-fail-turn");
ctl({ status: 500 });
await turn("a turn that fails", "conv-fail-turn", [...held, U("four")], { mayFail: true });
ctl({});
t = await turn("the turn after a failed turn", "conv-fail-turn", [...held, U("five")]);
expect("after a failed turn that the client dropped", t.saw, [...held, U("five")]);
// A client that sends the failed message again: the model sees it once. Then that reply is regenerated.
held = await three("conv-fail-retry", ["one", "two"]);
ctl({ status: 500 });
await turn("a turn that fails", "conv-fail-retry", [...held, U("three")], { mayFail: true });
ctl({});
t = await turn("the failed turn, sent again", "conv-fail-retry", [...held, U("three")]);
expect("a failed turn sent again is asked once", t.saw, [...held, U("three")]);
t = await turn("its reply, regenerated", "conv-fail-retry", [...held, U("three")]);
expect("a regenerate after a failed turn was sent again", t.saw, [...held, U("three")]);
// A client that keeps the failed message on screen and goes on: nothing is taken back.
held = await three("conv-fail-kept", ["one"]);
ctl({ status: 500 });
await turn("a turn that fails", "conv-fail-kept", [...held, U("two")], { mayFail: true });
ctl({});
t = await turn("going on with the failed message kept", "conv-fail-kept", [...held, U("two"), A(""), U("three")]);
if (!t.saw.includes("user:two") || t.saw.at(-1) !== "user:three" || !held.every((m) => t.saw.includes(m.role + ":" + m.content))) fail("a failed message the client kept was taken out of the conversation: " + JSON.stringify(t.saw));
// An ordinary turn the client leaves (Stop): the same. The next message, with the stopped one dropped,
// takes it back; and regenerating after that works.
held = await three("conv-stop", ["one", "two"]);
await leftWaiting("a turn the client leaves", "conv-stop", [...held, U("three")]);
t = await turn("the message after a stop", "conv-stop", [...held, U("four")]);
expect("after a stopped turn that the client dropped", t.saw, [...held, U("four")]);
t = await turn("its reply, regenerated", "conv-stop", [...held, U("four")]);
expect("a regenerate after a stopped turn", t.saw, [...held, U("four")]);

// A regular user's conversation is taken back the same way, in their own session.
held = await three("conv-user", ["alpha", "beta"], { user: "smoke-user", role: "user" });
t = await turn("a regular user regenerates", "conv-user", held.slice(0, 3), { user: "smoke-user", role: "user" });
expect("a regular user's regenerate", t.saw, held.slice(0, 3));

// No conversation id: never taken back, whatever the body says. These calls share the owner's one session.
// The same message sent twice is two turns, not a regenerate.
const none = [];
t = await turn("no conversation id, a message", "", [U("again")], { user: "smoke-plain" });
none.push(U("again"), A(t.reply));
t = await turn("no conversation id, the same message", "", [U("again")], { user: "smoke-plain" });
expect("a repeated message with no conversation id is a new turn", t.saw, [...none, U("again")]);
none.push(U("again"), A(t.reply));
for (const text of ["first", "second"]) { t = await turn("no conversation id", "", [U(text)], { user: "smoke-plain" }); none.push(U(text)); none.push(A(t.reply)); }
const sha = async (text) => Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)))).map((b) => b.toString(16).padStart(2, "0")).join("");
t = await turn("a body that names the gateway key", "", [U("third")], { user: "smoke-plain", metadata: { __mindstoneRewind: { keptUserHashes: [await sha("again"), await sha("again")], userHashes: [await sha("first"), await sha("second")] } } });
expect("a caller can't ask for a rewind through the request body", t.saw, [...none, U("third")]);
console.log("conversation checks passed");
JS

# A rewind is written down: one transcript event for each, and a log line.
REWINDS="$(grep -rl '"event":"conversation_rewound"\|"event": "conversation_rewound"' "${TEMP_RUNTIME}/mindstone" 2>/dev/null | wc -l | tr -d ' ')"
[[ "${REWINDS}" -ge 1 ]] || fail "no transcript records that a conversation was taken back"
EVENTS="$(find "${TEMP_RUNTIME}/mindstone" -name '*.jsonl' -exec grep -h 'conversation_rewound' {} + 2>/dev/null | grep -c '"role": \?"event"' || true)"
# regenerate, edit, first reply, a regenerate tried again, a failed turn dropped, a failed turn sent again
# and its regenerate, a stopped turn dropped and its regenerate, a regular user's; an edit sent again
# and its regenerate, the turn after two failed ones; an edit answered with only a proposal block, and
# its regenerate.
# The transcript never holds an image's base64 (#278): image parts are stored as the note.
grep -rlqF "[An image was attached here.]" "${TEMP_RUNTIME}" --include='*.jsonl' || fail "control: no transcript holds the image note, so the base64 check below reads nothing"
if grep -rlqE 'data:(image/png|application/pdf);base64' "${TEMP_RUNTIME}" --include='*.jsonl'; then fail "a transcript holds an attachment's base64: $(grep -rlE 'data:(image/png|application/pdf);base64' "${TEMP_RUNTIME}" --include='*.jsonl' | head -1)"; fi
[[ "${EVENTS}" == "27" ]] || fail "expected 27 rewinds in the transcripts (#252's root-parent control, #275's control, the image-turn regenerate, the resend-off regenerate and the text-file regenerate are one each; the stopped streamed regenerate and the stopped streamed edit stand; the edit is regenerated), found ${EVENTS}"
[[ "$(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log")" == "27" ]] || fail "expected 27 rewinds in the gateway log, found $(grep -c 'conversation taken back' "${TEMP_RUNTIME}/gateway.log")"
[[ "$(grep -c 'the client went away before the reply ended' "${TEMP_RUNTIME}/gateway.log")" == "5" ]] || fail "expected 5 stops in the gateway log"
grep -q 'could not be put back' "${TEMP_RUNTIME}/gateway.log" && fail "a regenerate that was not answered could not be put back"
grep -q 'conversation taken back 2 turn(s)' "${TEMP_RUNTIME}/gateway.log" || fail "the edit of the second message did not take back two turns"
grep -q 'conversation taken back 1 turn(s)' "${TEMP_RUNTIME}/gateway.log" || fail "the gateway log does not say a conversation was taken back"
[[ "$(find "${TEMP_RUNTIME}/mindstone/console/paths" -name '*.json' | wc -l | tr -d ' ')" -ge 10 ]] || fail "the conversations' paths were not recorded"
[[ "$(find "${TEMP_RUNTIME}/mindstone/console/paths" -name '*.json' -perm 600 | wc -l | tr -d ' ')" == "$(find "${TEMP_RUNTIME}/mindstone/console/paths" -name '*.json' | wc -l | tr -d ' ')" ]] || fail "a recorded path is not 0600"
grep -rq 'capital of France' "${TEMP_RUNTIME}/mindstone/console/paths" && fail "a recorded path holds the conversation's text"

echo "PASS: a regenerated reply and an edited message continue from where the conversation ends (the model sees the question once, none of the replaced reply), also for the first reply and for a regular user; each is written to the transcript and the log; an ordinary turn, a repeated question, a trimmed window, a summary, only the newest message, repeated messages, a reworded reply, two user messages, a different history, an edited first message, a caller that repeats itself without its history, windows over identical turns and a call with no conversation id take nothing out of the model's context; a regenerate that fails, answers with nothing or loses its client puts the old reply back; a failed or stopped turn that the client drops, sends again or regenerates is taken back and asked once"
