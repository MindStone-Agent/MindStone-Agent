#!/usr/bin/env bash
# Ollama Cloud models are recorded as reading images (#498), and models registered without that answer get
# it at the gateway's start (#296).
#
# A real gateway (base+127) and a stand-in Ollama Cloud (scripts/stub-ollama-cloud-show.mjs, base+128). The
# gateway runs with scripts/route-ollama-cloud.mjs, which sends https://ollama.com to the stub and refuses
# every other address that isn't loopback: the gateway uses Ollama Cloud's real fixed address and nothing
# leaves the machine. The stub answers like Ollama Cloud: deepseek-v4.1-flash reads images, gpt-oss:120b
# doesn't, and four models fail their lookup (500, a body that isn't JSON, a redirect, no answer).
#   A  Registering Ollama Cloud records image input from /api/show, with its key, at its fixed address.
#   B  An install registered without the flags (as before this change) gets them at the next start,
#      with the key it already holds; nothing is re-entered.
#   C  A model that already has an input is not asked and keeps it.
#   D  An Ollama Cloud entry whose address isn't Ollama Cloud's, one whose key source is refused (#476) and
#      one whose key is a gateway credential are never asked.
#   E  The key is in no log and no API response.
#   F  A local Ollama registered before #295 gets its flags at start, asked with no key.
#   G  A failed lookup records nothing (never text only), and the next start asks again.
#   H  The start-up check never holds the gateway: /health answers while a lookup hangs, each lookup has its
#      own time limit, and the log line has counts only.
#   I  models.json changed during the check (a provider added, an input set on the host) keeps the change.
# Every assertion is named; a failing one prints "FAIL [<id>]" and the run goes on, then exits non-zero.
# Binds base+127 and base+128: run one smoke at a time. Synthetic keys only; no live model calls.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-ollama-cloud-vision.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 127))"
STUB_PORT="$((SMOKE_PORT_BASE + 128))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  for pid in $(lsof -t -nP -iTCP:"${GATEWAY_PORT}" -sTCP:LISTEN 2>/dev/null); do kill "${pid}" >/dev/null 2>&1 || true; done
}
cleanup() {
  stop_gateway
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES
export SMOKE_GW_TOKEN="ocv-smoke-service-token-6a2f81c9d0"
export SMOKE_ADMIN_TOKEN="ocv-smoke-admin-token-93be17f4a5"
# The Ollama Cloud key the stub expects. Synthetic.
export CLOUD_KEY="OCV-SMOKE-CLOUD-KEY-4d1e8b27f6a3"
export STUB_PORT STUB_LOG="${TEMP_RUNTIME}/stub.log" STUB_EXPECTED_KEY="${CLOUD_KEY}"
export ROUTE_OLLAMA_CLOUD_PORT="${STUB_PORT}" ROUTE_LOG="${TEMP_RUNTIME}/route.log"
MODELS_JSON="${PI_CODING_AGENT_DIR}/models.json"
GATEWAY_LOG="${TEMP_RUNTIME}/gateway.log"
RESPONSES="${TEMP_RUNTIME}/responses.txt"
BODY="${TEMP_RUNTIME}/body.json"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
mkdir -p "${PI_CODING_AGENT_DIR}"
: >"${STUB_LOG}"; : >"${ROUTE_LOG}"; : >"${GATEWAY_LOG}"; : >"${RESPONSES}"
cd "${PROJECT_ROOT}"
echo "== Ollama Cloud vision smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

failures=0
fail() { echo "FAIL [$1] ${*:2}" >&2; failures=$((failures + 1)); }
pass() { echo "ok [$1] ${*:2}"; }
check() { local id="$1" label="$2"; shift 2; if "$@"; then pass "${id}" "${label}"; else fail "${id}" "${label}"; fi; }

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
c["updates"] = {"check": False}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

node scripts/stub-ollama-cloud-show.mjs &
stub_pid=$!
for _ in $(seq 1 40); do grep -q '"listening"' "${STUB_LOG}" 2>/dev/null && break; sleep 0.1; done

start_gateway() {
  echo "--- gateway start $1" >>"${GATEWAY_LOG}"
  NODE_OPTIONS="--import ${PROJECT_ROOT}/scripts/route-ollama-cloud.mjs" ./scripts/start-gateway.sh >>"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.25; done
  echo "the gateway did not start" >&2; tail -n 30 "${GATEWAY_LOG}" >&2; exit 1
}
ADMIN=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
# Every API response is kept for E.
post() { local status; status="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1")"; cat "${BODY}" >>"${RESPONSES}"; echo >>"${RESPONSES}"; echo "${status}"; }
get() { curl -s "${ADMIN[@]}" "${BASE}$1" | tee -a "${RESPONSES}"; echo >>"${RESPONSES}"; }
# input_of <provider> <model>: the model's input in models.json as JSON, "unset", or "absent".
input_of() { node -e 'const fs=require("fs"); if(!fs.existsSync(process.argv[1])){console.log("absent");process.exit(0)} const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); const m=(c.providers[process.argv[2]]?.models??[]).find((x)=>x.id===process.argv[3]); console.log(!m?"absent":m.input===undefined?"unset":JSON.stringify(m.input))' "${MODELS_JSON}" "$1" "$2"; }
# api_input_of <model id>: what GET /admin/models says the model takes.
api_input_of() { get /admin/models | node -e 'let s="";process.stdin.on("data",(d)=>s+=d).on("end",()=>{const b=JSON.parse(s); const m=(b.models??[]).find((x)=>x.id===process.argv[1]); console.log(!m?"absent":m.input===undefined?"unset":JSON.stringify(m.input))})' "$1"; }
# shows <path> <model> [auth]: how many /api/show requests the stub got for the model (with that auth).
shows() { node -e 'const [p,m,a]=process.argv.slice(1); const n=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((e)=>e.path===p&&e.model===m&&(a===undefined||String(e.auth)===a)).length; console.log(n)' "$@"; }
is() { [[ "$1" == "$2" ]]; }
not_contains() { ! grep -qF "$2" "$1"; }
mark_stub() { : >"${STUB_LOG}"; }
wait_log() { for _ in $(seq 1 120); do grep -qF -- "$1" "${GATEWAY_LOG}" && return 0; sleep 0.25; done; return 1; }

# set_models <json>: the providers object written as models.json, as a host edit would.
set_models() { PROVIDERS="$1" node -e 'const fs=require("fs"); fs.writeFileSync(process.argv[1], JSON.stringify({providers: JSON.parse(process.env.PROVIDERS)}, null, 2) + "\n", {mode: 0o600})' "${MODELS_JSON}"; }
cloud_entry() { # cloud_entry <apiKey json> <baseUrl> <models json>
  printf '{"name":"Ollama Cloud","baseUrl":"%s","api":"openai-completions","apiKey":%s,"models":%s}' "$2" "$1" "$3"
}
CLOUD_URL="https://ollama.com/v1"
LOCAL_URL="http://127.0.0.1:${STUB_PORT}/local/v1"

# A. Registration through the admin API, with the key from a stored secret.
start_gateway A
check A0 "advanced settings are granted (registering a provider needs them)" is "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200
check A0 "the key is stored as a secret" is "$(post /admin/secrets/ollama-cloud.key "{\"value\":\"${CLOUD_KEY}\"}")" 200
mark_stub
check A1 "registering Ollama Cloud from its listing answers 200" is "$(post /admin/providers/ollama-cloud '{"secret":"ollama-cloud.key"}')" 200 || true
grep -qE '"ok": *true' "${BODY}" || echo "registration answered: $(head -c 300 "${BODY}" | sed "s/${CLOUD_KEY}/<key>/g")" >&2
check A2 "registration records deepseek-v4.1-flash as reading images" is "$(input_of ollama-cloud deepseek-v4.1-flash)" '["text","image"]'
check A3 "registration records gpt-oss:120b as text only" is "$(input_of ollama-cloud gpt-oss:120b)" '["text"]'
check A4 "GET /admin/models gives deepseek-v4.1-flash image input" is "$(api_input_of ollama-cloud/deepseek-v4.1-flash)" '["text","image"]'
check A5 "GET /admin/models gives gpt-oss:120b text only" is "$(api_input_of ollama-cloud/gpt-oss:120b)" '["text"]'
check A6 "registration asked /api/show with the key" is "$(shows /api/show deepseek-v4.1-flash key)" 1
check A7 "registration never asked /api/show without the key" is "$(( $(shows /api/show deepseek-v4.1-flash) - $(shows /api/show deepseek-v4.1-flash key) ))" 0
for model in fail-500 fail-badjson fail-redirect fail-hang; do
  check G1 "registration records nothing for ${model}, whose lookup failed" is "$(input_of ollama-cloud "${model}")" unset
done
stop_gateway

# B, C, F, G, H, I. An install registered without the flags, as before this change: the key it already holds
# (as registration stores it), no input anywhere, plus a model whose input was set on the host, and a local
# Ollama registered before #295.
CLOUD_MODELS='[{"id":"deepseek-v4.1-flash"},{"id":"gpt-oss:120b"},{"id":"race-model"},{"id":"host-set","input":["text"]},{"id":"fail-500"},{"id":"fail-badjson"},{"id":"fail-redirect"},{"id":"fail-hang"}]'
LOCAL_ENTRY='{"name":"Ollama (local)","baseUrl":"'"${LOCAL_URL}"'","api":"openai-completions","apiKey":"ollama","models":[{"id":"llava-local"},{"id":"llama-local"}]}'
set_models '{"ollama-cloud":'"$(cloud_entry "\"${CLOUD_KEY}\"" "${CLOUD_URL}" "${CLOUD_MODELS}")"',"ollama":'"${LOCAL_ENTRY}"'}'
mark_stub
start_gateway B
# H: the check is running and one lookup hangs; the gateway answers meanwhile.
hang_seen=0
for _ in $(seq 1 80); do grep -q '"hang-open"' "${STUB_LOG}" && { hang_seen=1; break; }; sleep 0.1; done
check H0 "the start-up check asks Ollama Cloud on its own (the hanging lookup is open)" is "${hang_seen}" 1
health_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 -H "Authorization: Bearer ${SMOKE_GW_TOKEN}" "${BASE}/health" || true)"
still_open="$(grep -c '"hang-closed"' "${STUB_LOG}" || true)"
check H1 "/health answers while a start-up lookup hangs" is "${health_code}:${still_open}" "200:0"
# I: while the check waits, models.json changes on the host: a provider is added and race-model gets an input.
node -e '
const fs = require("fs"); const f = process.argv[1]; const c = JSON.parse(fs.readFileSync(f, "utf8"));
c.providers["added-during-check"] = { name: "Added", baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "x", models: [{ id: "m1" }] };
c.providers["ollama-cloud"].models.find((m) => m.id === "race-model").input = ["text"];
fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n", { mode: 0o600 });' "${MODELS_JSON}"
wait_log "model capabilities at start: ollama-cloud" || true
wait_log "model capabilities at start: ollama:" || true
check B1 "at start, deepseek-v4.1-flash is recorded as reading images" is "$(input_of ollama-cloud deepseek-v4.1-flash)" '["text","image"]'
check B2 "at start, gpt-oss:120b is recorded as text only" is "$(input_of ollama-cloud gpt-oss:120b)" '["text"]'
check B3 "GET /admin/models gives deepseek-v4.1-flash image input after the restart" is "$(api_input_of ollama-cloud/deepseek-v4.1-flash)" '["text","image"]'
check B4 "the start-up lookups to Ollama Cloud carry its key" is "$(shows /api/show gpt-oss:120b key)" 1
check B5 "no start-up lookup to Ollama Cloud went without its key" is "$(node -e 'console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((e)=>e.path==="/api/show"&&e.auth!=="key").length)')" 0
check C1 "a model with an input set on the host is not asked" is "$(shows /api/show host-set)" 0
check C2 "a model with an input set on the host keeps it" is "$(input_of ollama-cloud host-set)" '["text"]'
for model in fail-500 fail-badjson fail-redirect fail-hang; do
  check G2 "at start, nothing is recorded for ${model}, whose lookup failed" is "$(input_of ollama-cloud "${model}")" unset
done
check H2 "each start-up lookup has its own limit (the hanging one is dropped well before the provider's)" node -e 'const e=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).find((x)=>x.event==="hang-closed"); process.exit(e&&e.heldMs<6500?0:1)'
check H3 "the start-up check logs counts for the unanswered models" grep -qE 'model capabilities at start: ollama-cloud: 2 of 7 recorded \(1 read images\); 5 unanswered or failed' "${GATEWAY_LOG}"
check I1 "a provider added during the start-up check is still in models.json" is "$(input_of added-during-check m1)" unset
check I2 "an input set on the host during the start-up check is kept" is "$(input_of ollama-cloud race-model)" '["text"]'
check F1 "at start, a local Ollama model that reads images is recorded so" is "$(input_of ollama llava-local)" '["text","image"]'
check F2 "at start, a local Ollama model without vision is recorded as text only" is "$(input_of ollama llama-local)" '["text"]'
check F3 "a local Ollama is asked with no key" is "$(shows /local/api/show llava-local null)" 1
stop_gateway

# G: the next start asks again about the models whose lookup failed, and only about them.
mark_stub
start_gateway G
for _ in $(seq 1 120); do [[ "$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}")" -ge 2 ]] && break; sleep 0.25; done
check G3 "the next start asks again about a model whose lookup failed" is "$(shows /api/show fail-500 key)" 1
check G4 "the next start doesn't ask about a model already recorded" is "$(shows /api/show deepseek-v4.1-flash)" 0
stop_gateway

# D. Never asked: an Ollama Cloud entry at another address, a refused key source (#476), a gateway credential as the key.
D_MODELS='[{"id":"deepseek-v4.1-flash"}]'
run_d() { # run_d <id> <label> <apiKey json> <baseUrl> <skip words>
  set_models '{"ollama-cloud":'"$(cloud_entry "$3" "$4" "${D_MODELS}")"'}'
  mark_stub
  local before; before="$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}" || true)"
  start_gateway "$1"
  for _ in $(seq 1 80); do [[ "$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}")" -gt "${before}" ]] && break; sleep 0.25; done
  check "$1" "$2: not asked" is "$(node -e 'console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((e)=>/api\/show$/.test(e.path??"")).length)')" 0
  check "$1" "$2: nothing recorded" is "$(input_of ollama-cloud deepseek-v4.1-flash)" unset
  check "$1" "$2: the log says why, in counts" grep -qF "1 model(s) with no recorded input not asked ($5)" "${GATEWAY_LOG}"
  stop_gateway
}
run_d D1 "an Ollama Cloud entry whose address isn't Ollama Cloud's" "\"${CLOUD_KEY}\"" "http://127.0.0.1:${STUB_PORT}/v1" "its address isn't Ollama Cloud's"
run_d D2 "an Ollama Cloud key source refused by the policy (a command)" "\"!printf ${CLOUD_KEY}\"" "${CLOUD_URL}" "its key source is refused or can't be resolved"
run_d D3 "an Ollama Cloud key that is the gateway's own token" "\"${SMOKE_GW_TOKEN}\"" "${CLOUD_URL}" "its key carries a gateway credential"
check D4 "the gateway's own token never reached the stub" not_contains "${STUB_LOG}" "${SMOKE_GW_TOKEN}"

# E. The key is in no log and no API response. (The stub logs only whether the key matched.)
check E1 "the key is not in the gateway log" not_contains "${GATEWAY_LOG}" "${CLOUD_KEY}"
check E2 "the key is not in any API response" not_contains "${RESPONSES}" "${CLOUD_KEY}"
check E3 "the key is not in the admin audit log" not_contains "${TEMP_RUNTIME}/mindstone/admin/audit.jsonl" "${CLOUD_KEY}"
check E4 "the fetch router sent nothing past loopback but Ollama Cloud's address" not_contains "${ROUTE_LOG}" "blocked"
check E5 "the start-up log lines have counts, not addresses" bash -c '! grep "model capabilities at start" "$1" | grep -qE "https?://|127\.0\.0\.1"' _ "${GATEWAY_LOG}"

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} assertion(s) failed" >&2
  echo "--- gateway log (tail)" >&2; tail -n 20 "${GATEWAY_LOG}" >&2
  exit 1
fi
echo "PASS: Ollama Cloud vision: registration and the start-up check record image input from /api/show with the key at the fixed address only; failed lookups record nothing and are asked again; the check never holds /health; host changes made meanwhile are kept; the key is in no log or response"
