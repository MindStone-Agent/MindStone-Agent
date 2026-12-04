#!/usr/bin/env bash
# Regenerate and edit smoke (#210): a Console conversation is sent whole every turn. When it holds
# fewer turns than the session does, the user took turns back, and the next reply is written from
# where the conversation ends, not on top of the turns that were taken back.
#   - regenerate (the same question again, the old reply gone): the model sees the question once
#     and none of the old reply
#   - edit an earlier message: the model sees the conversation up to the edit, then the new text
#   - regenerate the first message of a conversation
#   - an ordinary next turn, a repeated question asked on purpose, and a client that holds a
#     different history (it trims a long conversation itself) leave the session as it is
#   - a call with no conversation id is never rewound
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
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
fail() { echo "FAIL: $*" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

# The rule on its own.
node --input-type=module <<'JS' || fail "the rewind rule"
import { piSessionRewindPoint, piSessionUserTextHash as h, rewindPiSessionToClientHistory } from "./packages/mindstone-gateway/dist/pi-session-executor.js";
const user = (id, parentId, text) => ({ id, parentId, type: "message", message: { role: "user", content: [{ type: "text", text }] } });
const reply = (id, parentId, text) => ({ id, parentId, type: "message", message: { role: "assistant", content: [{ type: "text", text }] } });
const branch = [user("u1", null, "one"), reply("a1", "u1", "r1"), { id: "x", parentId: "a1", type: "custom" }, user("u2", "x", " two "), reply("a2", "u2", "r2"), user("u3", "a2", "three"), reply("a3", "u3", "r3")];
const bad = [];
const is = (label, got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(label + ": " + JSON.stringify(got)); };
is("the whole conversation", piSessionRewindPoint(branch, [h("one"), h("two"), h("three")]), { rewind: false });
is("regenerate the last reply", piSessionRewindPoint(branch, [h("one"), h("two")]), { rewind: true, leafId: "a2", droppedUserTurns: 1 });
is("edit the second message", piSessionRewindPoint(branch, [h("one")]), { rewind: true, leafId: "x", droppedUserTurns: 2 });
is("regenerate the first message", piSessionRewindPoint(branch, []), { rewind: true, leafId: null, droppedUserTurns: 3 });
is("a different history", piSessionRewindPoint(branch, [h("one"), h("other")]), { rewind: false });
is("a client that trimmed the start", piSessionRewindPoint(branch, [h("two")]), { rewind: false });
is("more than the session holds", piSessionRewindPoint(branch, [h("one"), h("two"), h("three"), h("four")]), { rewind: false });
is("an empty session", piSessionRewindPoint([], []), { rewind: false });
// Applied to a session: the leaf moves to the entry before the first turn taken back, or to the start.
const manager = (entries) => { const calls = []; return { calls, getBranch: () => entries, branch: (id) => calls.push("branch " + id), resetLeaf: () => calls.push("reset") }; };
let m = manager(branch);
is("applied: regenerate the last reply", [rewindPiSessionToClientHistory(m, [h("one"), h("two")]), m.calls], [{ rewound: true, droppedUserTurns: 1 }, ["branch a2"]]);
m = manager(branch);
is("applied: regenerate the first message", [rewindPiSessionToClientHistory(m, []), m.calls], [{ rewound: true, droppedUserTurns: 3 }, ["reset"]]);
m = manager(branch);
is("applied: nothing taken back", [rewindPiSessionToClientHistory(m, [h("one"), h("two"), h("three")]), m.calls], [{ rewound: false, droppedUserTurns: 0 }, []]);
for (const notHashes of [undefined, "x", ["one"], [h("one"), 2]]) { m = manager(branch); is("applied: not a list of hashes", [rewindPiSessionToClientHistory(m, notHashes), m.calls], [{ rewound: false, droppedUserTurns: 0 }, []]); }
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
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "builtinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: records the user and assistant messages it is sent, and answers "reply N to: <last user text>".
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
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
    const last = seen.filter((s) => s.startsWith("user:")).at(-1) || "user:";
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "reply " + n + " to: " + last.slice(5) }, null));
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

# say CONVERSATION MESSAGES_JSON: one turn as the Console sends it (the whole conversation), prints the status.
say() {
  local headers=(-H 'Content-Type: application/json' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-user-role: admin')
  [[ -n "$1" ]] && headers+=(-H "x-mindstone-conversation-id: $1")
  curl -s --max-time 60 -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' "${headers[@]}" -d '{"model":"mindstone/default","messages":'"$2"'}' "${URL}/v1/chat/completions"
}
ok() { [[ "$(say "$1" "$2")" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "$3 was not answered"; }; }
# saw EXPECTED_JSON LABEL: the last request the model was sent is exactly these user and assistant messages.
saw() { node -e 'const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n"); const got = rows.at(-1); const want = JSON.stringify(JSON.parse(process.argv[2])); if (got !== want) { console.error("the model was sent\n  " + got + "\nnot\n  " + want); process.exit(1); }' "${STUB_LOG}" "$1" || fail "$2"; }

# A conversation of two turns.
ok conv-a '[{"role":"user","content":"What is the capital of France?"}]' "turn 1"
saw '["user:What is the capital of France?"]' "turn 1"
ok conv-a '[{"role":"user","content":"What is the capital of France?"},{"role":"assistant","content":"reply 1 to: What is the capital of France?"},{"role":"user","content":"And of Spain?"}]' "turn 2"
saw '["user:What is the capital of France?","assistant:reply 1 to: What is the capital of France?","user:And of Spain?"]' "turn 2: an ordinary next turn adds to the session"

# Regenerate turn 2: the Console sends the conversation without the old reply, ending in the same question.
ok conv-a '[{"role":"user","content":"What is the capital of France?"},{"role":"assistant","content":"reply 1 to: What is the capital of France?"},{"role":"user","content":"And of Spain?"}]' "regenerating turn 2"
saw '["user:What is the capital of France?","assistant:reply 1 to: What is the capital of France?","user:And of Spain?"]' "regenerate: the model should see the question once and none of the old reply"

# The regenerated reply is the conversation now: the next turn follows it, not the reply that was replaced.
ok conv-a '[{"role":"user","content":"What is the capital of France?"},{"role":"assistant","content":"reply 1 to: What is the capital of France?"},{"role":"user","content":"And of Spain?"},{"role":"assistant","content":"reply 3 to: And of Spain?"},{"role":"user","content":"Thanks."}]' "the turn after a regenerate"
saw '["user:What is the capital of France?","assistant:reply 1 to: What is the capital of France?","user:And of Spain?","assistant:reply 3 to: And of Spain?","user:Thanks."]' "after a regenerate the conversation continues from the new reply"

# Edit the second message: the conversation up to the first reply, then the new text.
ok conv-a '[{"role":"user","content":"What is the capital of France?"},{"role":"assistant","content":"reply 1 to: What is the capital of France?"},{"role":"user","content":"And of Portugal?"}]' "an edited second message"
saw '["user:What is the capital of France?","assistant:reply 1 to: What is the capital of France?","user:And of Portugal?"]' "edit: the model should see the conversation up to the edit, then the new text"

# Regenerate the first message of the conversation.
ok conv-a '[{"role":"user","content":"What is the capital of France?"}]' "regenerating the first message"
saw '["user:What is the capital of France?"]' "regenerate of the first message: the model should see it alone"

# A repeated question asked on purpose is a new turn.
ok conv-b '[{"role":"user","content":"ping"}]' "conversation b, turn 1"
ok conv-b '[{"role":"user","content":"ping"},{"role":"assistant","content":"reply 7 to: ping"},{"role":"user","content":"ping"}]' "conversation b, the same question again"
saw '["user:ping","assistant:reply 7 to: ping","user:ping"]' "a question repeated on purpose is a new turn"

# A client that holds a different history (it dropped the start of a long conversation) changes nothing.
ok conv-b '[{"role":"user","content":"something else entirely"},{"role":"assistant","content":"x"},{"role":"user","content":"next"}]' "a client with a different history"
saw '["user:ping","assistant:reply 7 to: ping","user:ping","assistant:reply 8 to: ping","user:next"]' "a different history must not rewind the session"

# No conversation id: a caller that sends only its newest message keeps its session.
ok '' '[{"role":"user","content":"first"}]' "a call with no conversation id"
ok '' '[{"role":"user","content":"second"}]' "a second call with no conversation id"
saw '["user:first","assistant:reply 10 to: first","user:second"]' "a caller with no conversation id must not be rewound"

echo "PASS: a regenerated reply and an edited message continue from where the conversation ends (the model sees the question once, none of the replaced reply); the first message can be regenerated; an ordinary turn, a repeated question, a different history and a call with no conversation id leave the session as it is"
