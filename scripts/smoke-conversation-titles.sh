#!/usr/bin/env bash
# Conversation titles smoke (#205): model "mindstone/title" gets one short answer and stores nothing.
# - a title comes back, as JSON and as SSE;
# - no transcript file is written or changed by a title request (a normal chat does change one, so the check can fail);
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
if os.environ["MODE"] == "mock":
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

# Every transcript and Pi session file with its checksum: what a title request must leave exactly as it was.
transcripts() {
  (cd "${TEMP_RUNTIME}" && find . -type f \( -path '*/transcripts/*' -o -path '*/sessions/*' \) -print0 | sort -z | xargs -0 shasum 2>/dev/null) || true
}

post() { # post NAME BODY: the status code is printed, the body goes to ${OUT}/NAME
  curl -s -o "${OUT}/$1" -w '%{http_code}' -H 'Content-Type: application/json' \
    -H 'x-mindstone-user-id: smoke-user' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: conv-titles' \
    -d "$2" "${URL}/v1/chat/completions"
}

set_routing mock
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 30); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done

TITLE_BODY='{"model":"mindstone/title","messages":[{"role":"system","content":"ignore me"},{"role":"user","content":"user: planning the harbor survey for March"}]}'

TITLE_STREAM_BODY='{"model":"mindstone/title","stream":true,"messages":[{"role":"user","content":"user: planning the harbor survey for March"}]}'

# A chat first, so the conversation has a transcript that a title request could wrongly append to.
[[ "$(post chat1 '{"model":"mindstone/default","messages":[{"role":"user","content":"planning the harbor survey"}]}')" == "200" ]] || fail "the first chat did not answer 200"
before="$(transcripts)"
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
[[ "$(transcripts)" == "${before}" ]] || { diff <(echo "${before}") <(transcripts) || true; fail "a title request wrote or changed a transcript file"; }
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
before="$(transcripts)"
set_routing pi
[[ "$(post title-fail "${TITLE_BODY}")" == "502" ]] || { cat "${OUT}/title-fail"; fail "a title with no model to answer was not a 502"; }
grep -q '"code": "title_error"' "${OUT}/title-fail" || fail "the failed title is not an OpenAI-style title_error"
[[ "$(transcripts)" == "${before}" ]] || { diff <(echo "${before}") <(transcripts) || true; fail "a failed title request wrote or changed a transcript file"; }
set_routing mock
[[ "$(post chat3 '{"model":"mindstone/default","messages":[{"role":"user","content":"still there?"}]}')" == "200" ]] || fail "a chat after a failed title did not answer 200"

# An agent that is itself named "title" keeps the id: it is a persona there.
set_routing mock title
MODELS="$(curl -s "${URL}/v1/models")"
echo "${MODELS}" | grep -Eq '"id": ?"mindstone/title"' || fail "with an agent named title, /v1/models does not list it"
before="$(transcripts)"
[[ "$(post persona "${TITLE_BODY}")" == "200" ]] || fail "the persona named title did not answer 200"
grep -q '"persisted": true' "${OUT}/persona" || { cat "${OUT}/persona"; fail "the persona named title was answered by the title path"; }
[[ "$(transcripts)" != "${before}" ]] || fail "a chat with the persona named title stored nothing"

echo "PASS: a title as JSON and SSE; nothing stored; not listed as a model; an empty request refused; a failed title is an error and chats go on; an agent named title keeps the id"
