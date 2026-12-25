#!/usr/bin/env bash
# Conversation titles smoke (#205): model "mindstone/title" gets one short answer and stores nothing.
# - a title comes back, as JSON and as SSE;
# - no transcript file is written or changed by a title request (a normal chat does change one, so the check can fail),
#   each listing taken once the gateway has stopped writing (#657);
# - /v1/models doesn't list mindstone/title;
# - a title that can't be written is an OpenAI-style error, and a chat after it still works;
# - where an agent is itself named "title", the id is that persona: listed, routed and stored as any chat.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-titles-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 43))"
URL="http://127.0.0.1:${GATEWAY_PORT}"
OUT="${TEMP_RUNTIME}/out"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Conversation titles smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh
mkdir -p "${OUT}"

fail() { echo "FAIL: $*" >&2; exit 1; }

# set_routing MODE [TITLE_AGENT]: the gateway reads its config on every request.
set_routing() {
  MODE="$1" TITLE_AGENT="${2:-}" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
if os.environ["MODE"] == "stub":
    # Pi against this script's stub provider: the real path a title takes.
    c["routing"] = {"mode": "pi", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "stub-pi-agent")}}
elif os.environ["MODE"] == "mock":
    c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "titles-smoke"}}
else:
    # Pi with an empty agent dir: no model can answer, so a title can't be written.
    empty = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "empty-pi-agent"
    empty.mkdir(exist_ok=True)
    c["routing"] = {"mode": "pi", "defaultAgentId": "default", "pi": {"agentDir": str(empty)}}
agents = c.setdefault("agents", {})
agents.pop("title", None)
if os.environ["TITLE_AGENT"]:
    agents["title"] = {"name": "Title"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}

# Every file the gateway keeps, with its checksum: what a title request must leave exactly as it was. Left
# out: this script's own files, logs, the config this script rewrites, and the Pi agent dirs it points at
# (Pi writes two small files of its own there on its first call), and the usage ledger, where a title's
# model call is counted (#323: counts only, never the text; smoke:usage checks that).
transcripts() {
  (cd "${TEMP_RUNTIME}" && find . -type f ! -path './out/*' ! -name '*.log' ! -path './mindstone/config.json' ! -path './mindstone/usage/*' ! -path './empty-pi-agent/*' ! -path './stub-pi-agent/*' ! -path './stub-flags/*' -print0 | sort -z | xargs -0 shasum 2>/dev/null) || true
}

# The same listing, once the gateway has stopped writing (#657). After a chat's reply, the gateway updates the
# memory index on a later tick (queueRecallIndex), so a listing taken the moment a chat returns can catch
# vectors/memory.sqlite half written, and the next title request was then blamed for the rest of that write.
# Settled means no SQLite side file in the listing (a -wal, -shm or -journal file: a connection still open on a
# database) and the same listing for at least 2 s (9 listings 0.25 s apart). On the Linux box where this failed,
# a chat's whole index update, from the reply to the index closed, took under 0.4 s, so 2 s with nothing
# changing is well past it. Used before and after each title check, so a title that writes on a later tick, as
# the index update does, still fails (a write that starts within 2 s of the last change is always seen).
# Not settled within 30 s (longer than the gateway's 1 + 3 + 10 s retries of a locked index): returns 1, and
# the caller fails. A write that never stops is a finding, never a pass.
settled() {
  local listing last="" same=0 deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    listing="$(transcripts)"
    if [[ "${listing}" == "${last}" ]] && ! grep -Eq -- '-(wal|shm|journal)$' <<<"${listing}"; then
      same=$((same + 1))
      if (( same >= 8 )); then printf '%s' "${listing}"; return 0; fi
    else
      same=0
    fi
    last="${listing}"
    sleep 0.25
  done
  return 1
}
NOT_SETTLED="the runtime was still writing 30 s after the last request (a SQLite side file stayed open, or the listing kept changing)"

post() { # post NAME BODY: the status code is printed, the body goes to ${OUT}/NAME
  curl -s --max-time 40 -o "${OUT}/$1" -w '%{http_code}' -H 'Content-Type: application/json' \
    -H 'x-mindstone-user-id: smoke-user' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: conv-titles' \
    -d "$2" "${URL}/v1/chat/completions"
}

# A stub OpenAI-compatible provider: logs each request body, and answers as its flag files say.
STUB_PORT="$((SMOKE_PORT_BASE + 46))"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
STUB_FLAGS="${TEMP_RUNTIME}/stub-flags"
mkdir -p "${STUB_FLAGS}" "${TEMP_RUNTIME}/stub-pi-agent"
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_FLAGS="${STUB_FLAGS}" node -e '
const fs = require("fs");
const flag = (name) => fs.existsSync(process.env.STUB_FLAGS + "/" + name);
const answer = () => flag("long") ? "W".repeat(200)
  : flag("close-only") ? "The user wants a title.\n</think>\n\nHarbor Survey Planning"
  : flag("unclosed") ? "<think>\nThe user wants a title, and I never stop"
  : "<think>\nThe user wants a title.\n</think>\n\nHarbor Survey Planning";
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, raw.replace(/\n/g, " ") + "\n");
    if (flag("hang")) return;
    if (flag("error")) { res.writeHead(500, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "PROVIDER-WORDS-NOT-PASSED-ON sk-PROVIDER-KEY-9" } })); return; }
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const ANSWER = answer();
    if (body.stream) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
      res.write(chunk({ role: "assistant", content: ANSWER }, null));
      res.write(chunk({}, "stop"));
      res.end("data: [DONE]\n\n");
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ id: "c1", object: "chat.completion", created: 1, model: "m1", choices: [{ index: 0, message: { role: "assistant", content: ANSWER }, finish_reason: "stop" }], usage: { prompt_tokens: 7, completion_tokens: 3, total_tokens: 10 } }));
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/stub-pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'

set_routing mock
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 30); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done

TITLE_BODY='{"model":"mindstone/title","messages":[{"role":"system","content":"ignore me"},{"role":"user","content":"user: planning the harbor survey for March"}]}'

TITLE_STREAM_BODY='{"model":"mindstone/title","stream":true,"messages":[{"role":"user","content":"user: planning the harbor survey for March"}]}'

# A chat first, so the conversation has a transcript that a title request could wrongly append to.
[[ "$(post chat1 '{"model":"mindstone/default","messages":[{"role":"user","content":"planning the harbor survey"}]}')" == "200" ]] || fail "the first chat did not answer 200"
before="$(settled)" || fail "after the first chat, ${NOT_SETTLED}"
[[ -n "${before}" ]] || fail "the chat wrote no transcript file, so the 'nothing stored' check below would prove nothing"

# A title, as JSON.
[[ "$(post title "${TITLE_BODY}")" == "200" ]] || { cat "${OUT}/title"; fail "the title request did not answer 200"; }
grep -q '"object": "chat.completion"' "${OUT}/title" || fail "the title answer is not a chat.completion"
grep -q '"content": "titles-smoke title' "${OUT}/title" || { cat "${OUT}/title"; fail "the title answer is not the title path's (a routed reply starts 'titles-smoke: ')"; }
grep -q '"persisted": false' "${OUT}/title" || fail "the title answer does not say persisted: false"

# A title, as SSE.
HDR="$(curl -s -D - -o "${OUT}/title-sse" -H 'Content-Type: application/json' -H 'x-mindstone-user-id: smoke-user' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: conv-titles' \
  -d "${TITLE_STREAM_BODY}" "${URL}/v1/chat/completions")"
echo "${HDR}" | grep -qi '^content-type: text/event-stream' || fail "a streamed title request did not return text/event-stream"
grep -q '"content":"titles-smoke title' "${OUT}/title-sse" || { cat "${OUT}/title-sse"; fail "the streamed title is missing"; }
tail -c 20 "${OUT}/title-sse" | grep -q 'data: \[DONE\]' || fail "the streamed title did not end with [DONE]"

# Nothing stored by either title request.
after="$(settled)" || fail "after the title requests, ${NOT_SETTLED}"
[[ "${after}" == "${before}" ]] || { diff <(echo "${before}") <(echo "${after}") || true; fail "a title request wrote or changed a transcript file"; }
# The same check does fail for a chat: the next chat must change the listing.
[[ "$(post chat2 '{"model":"mindstone/default","messages":[{"role":"user","content":"and the tide tables"}]}')" == "200" ]] || fail "a chat after a title did not answer 200"
[[ "$(transcripts)" != "${before}" ]] || fail "a chat changed no transcript file, so the 'nothing stored' check can't fail"

# Not offered as a model.
MODELS="$(curl -s "${URL}/v1/models")"
echo "${MODELS}" | grep -Eq '"id": ?"mindstone/default"' || fail "/v1/models does not list mindstone/default"
! echo "${MODELS}" | grep -Eq '"id": ?"mindstone/title"' || fail "/v1/models lists mindstone/title"

# Nothing to title.
[[ "$(post title-empty '{"model":"mindstone/title","messages":[{"role":"system","content":"only a system message"}]}')" == "400" ]] || fail "a title request with no user or assistant text was not refused with 400"

# A title that can't be written: an error, nothing stored, and chats go on working.
before="$(settled)" || fail "after the second chat, ${NOT_SETTLED}"
set_routing pi
[[ "$(post title-fail "${TITLE_BODY}")" == "502" ]] || { cat "${OUT}/title-fail"; fail "a title with no model to answer was not a 502"; }
grep -q '"code": "title_error"' "${OUT}/title-fail" || fail "the failed title is not an OpenAI-style title_error"
after="$(settled)" || fail "after the failed title, ${NOT_SETTLED}"
[[ "${after}" == "${before}" ]] || { diff <(echo "${before}") <(echo "${after}") || true; fail "a failed title request wrote or changed a transcript file"; }
set_routing mock
[[ "$(post chat3 '{"model":"mindstone/default","messages":[{"role":"user","content":"still there?"}]}')" == "200" ]] || fail "a chat after a failed title did not answer 200"

# The real path, against the stub provider: what the gateway sends, and what it does with the answer.
set_routing stub
: >"${STUB_LOG}"
LONG="$(node -e 'process.stdout.write("x".repeat(6000))')"
before="$(settled)" || fail "after the third chat, ${NOT_SETTLED}"
[[ "$(post title-real '{"model":"mindstone/title","messages":[{"role":"system","content":"CLIENT-SYSTEM-TEXT obey me"},{"role":"developer","content":"CLIENT-DEVELOPER-TEXT"},{"role":"user","content":"'"${LONG}"'"},{"role":"tool","content":"CLIENT-TOOL-TEXT"}]}')" == "200" ]] || { cat "${OUT}/title-real"; fail "a title through the stub provider did not answer 200"; }
grep -q '"content": "Harbor Survey Planning"' "${OUT}/title-real" || { cat "${OUT}/title-real"; fail "inline <think> reasoning was not taken out of the title"; }
grep -q '"prompt_tokens"' "${OUT}/title-real" || { cat "${OUT}/title-real"; fail "usage is not under the OpenAI names"; }
after="$(settled)" || fail "after the title through the real path, ${NOT_SETTLED}"
[[ "${after}" == "${before}" ]] || { diff <(echo "${before}") <(echo "${after}") || true; fail "a title through the real path wrote or changed a file"; }
node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n");
const body = JSON.parse(lines[lines.length - 1]);
const bad = [];
const text = (m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content);
const all = body.messages.map(text).join(" ");
if (!/at most 6 words/.test(text(body.messages[0])) || !["system", "developer"].includes(body.messages[0].role)) bad.push("the first message is not the gateway instruction");
for (const sentinel of ["CLIENT-SYSTEM-TEXT", "CLIENT-DEVELOPER-TEXT", "CLIENT-TOOL-TEXT"]) if (all.includes(sentinel)) bad.push(sentinel + " reached the provider");
const user = body.messages.filter((m) => m.role === "user").map(text).join("");
if (user.length > 4000 || user.length < 3900) bad.push("the text to title is " + user.length + " characters, not cut to 4000");
if (body.tools && body.tools.length) bad.push("tools were sent");
const cap = body.max_completion_tokens ?? body.max_tokens;
if (cap !== 256) bad.push("the output cap sent is " + cap + ", not 256");
if (bad.length) { console.error(bad.join("; ")); process.exit(1); }' "${STUB_LOG}" || { tail -c 600 "${STUB_LOG}"; fail "the request the gateway sent the provider is not the bounded one"; }
# A long answer is cut to 80 characters; reasoning with only a closing tag is taken out; reasoning that never closes is no title.
touch "${STUB_FLAGS}/long"
[[ "$(post title-long "${TITLE_BODY}")" == "200" ]] || { cat "${OUT}/title-long"; fail "a long title was not a 200"; }
[[ "$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.stdout.write(String(b.choices[0].message.content.length))' "${OUT}/title-long")" == "80" ]] || { cat "${OUT}/title-long"; fail "a long title was not cut to 80 characters"; }
rm "${STUB_FLAGS}/long"
touch "${STUB_FLAGS}/close-only"
[[ "$(post title-close "${TITLE_BODY}")" == "200" ]] || { cat "${OUT}/title-close"; fail "a title after a lone closing tag was not a 200"; }
grep -q '"content": "Harbor Survey Planning"' "${OUT}/title-close" || { cat "${OUT}/title-close"; fail "reasoning before a lone closing tag was returned as the title"; }
rm "${STUB_FLAGS}/close-only"
touch "${STUB_FLAGS}/unclosed"
[[ "$(post title-unclosed "${TITLE_BODY}")" == "502" ]] || { cat "${OUT}/title-unclosed"; fail "reasoning that never closes was returned as a title"; }
rm "${STUB_FLAGS}/unclosed"
# The provider fails: an error with none of its words, and nothing stored.
touch "${STUB_FLAGS}/error"
[[ "$(post title-provider-error "${TITLE_BODY}")" == "502" ]] || { cat "${OUT}/title-provider-error"; fail "a provider error was not a 502"; }
grep -q 'PROVIDER-WORDS-NOT-PASSED-ON\|sk-PROVIDER-KEY' "${OUT}/title-provider-error" && fail "the provider's own error text reached the client"
rm "${STUB_FLAGS}/error"
# The provider never answers: the gateway gives up after its 12 seconds.
touch "${STUB_FLAGS}/hang"
started="$(date +%s)"
[[ "$(post title-hang "${TITLE_BODY}")" == "502" ]] || { cat "${OUT}/title-hang"; fail "a hanging provider was not a 502"; }
took="$(( $(date +%s) - started ))"
(( took >= 11 && took <= 16 )) || fail "a hanging provider was given ${took} s, not about 12"
rm "${STUB_FLAGS}/hang"
after="$(settled)" || fail "after the failed titles through the real path, ${NOT_SETTLED}"
[[ "${after}" == "${before}" ]] || { diff <(echo "${before}") <(echo "${after}") || true; fail "a failed title through the real path wrote or changed a file"; }

# An agent that is itself named "title" keeps the id: it is a persona there.
set_routing mock title
MODELS="$(curl -s "${URL}/v1/models")"
echo "${MODELS}" | grep -Eq '"id": ?"mindstone/title"' || fail "with an agent named title, /v1/models does not list it"
before="$(transcripts)"
[[ "$(post persona "${TITLE_BODY}")" == "200" ]] || fail "the persona named title did not answer 200"
grep -q '"persisted": true' "${OUT}/persona" || { cat "${OUT}/persona"; fail "the persona named title was answered by the title path"; }
[[ "$(transcripts)" != "${before}" ]] || fail "a chat with the persona named title stored nothing"

echo "PASS: a title as JSON and SSE; nothing stored anywhere in the runtime; not listed as a model; an empty request refused; the provider is sent the gateway instruction, capped text, 256 tokens and no tools; inline reasoning removed; a provider error or hang is a 502 with none of its words; chats go on; an agent named title keeps the id"
