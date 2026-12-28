#!/usr/bin/env bash
# Ollama Cloud models are recorded as reading images (#498), and models registered without that answer get
# it at the gateway's start (#296).
#
# A real gateway (base+127) and a stand-in Ollama Cloud (scripts/stub-ollama-cloud-show.mjs, base+128). The
# gateway runs with scripts/route-ollama-cloud.mjs, which sends https://ollama.com to the stub and refuses
# every other address that isn't loopback: the gateway uses Ollama Cloud's real fixed address and nothing
# leaves the machine. The stub answers like Ollama Cloud: /api/show needs no key; deepseek-v4.1-flash reads
# images, gpt-oss:120b doesn't, needs-key answers 401 without the key, and four models fail their lookup
# (500, a body that isn't JSON, a redirect, no answer).
#   A  Registering Ollama Cloud records image input from /api/show at its fixed address, asked with no key;
#      only a 401 is asked again, once, with the key.
#   B  An install registered without the flags (as before this change) gets them at the next start; the
#      one keyed retry uses the key it already holds, so nothing is re-entered.
#   C  A model that already has an input is not asked and keeps it.
#   D  An Ollama Cloud entry whose address isn't Ollama Cloud's, and a local Ollama entry at a public
#      address, are never asked. With a key source refused by the policy (#476), a key that is a gateway
#      credential, or a key that is a command, the keyless lookups still run, no key is sent and no command
#      runs. A models.json that doesn't parse, or is a link, is never rewritten.
#   E  The key is in no log and no API response.
#   F  A local Ollama registered before #295 gets its flags at start, asked with no key.
#   G  A failed lookup records nothing (never text only), and the next start asks again. A redirect is never
#      followed, also on the keyed retry.
#   H  The start-up check never holds the gateway: /health answers while a lookup hangs; each lookup has its
#      own time limit, each provider 8 seconds, and at most 100 models are asked; the log line has counts
#      only, embedding models counted apart.
#   R  The fetch router is in place: a gate, so nothing is sent unless it is (a positive control for E4).
#   K  A key the service refuses is sent once for the provider, not once for each model; once the key is
#      accepted, the remaining keyed retries go together, and a 403 on one model refuses only that model.
# Each gateway start prints its elapsed time ("time: <phase> at <n> s") so a slow run shows where it waited.
#   I  models.json changed during the check (a provider added, an input set on the host) keeps the change.
# Every assertion is named; a failing one prints "FAIL [<id>]" and the run goes on, then exits non-zero.
# Binds base+127 and base+128: run one smoke at a time. Synthetic keys only; no live model calls.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-ollama-cloud-vision.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 127))"
STUB_PORT="$((SMOKE_PORT_BASE + 128))"
stop_gateway() {
  local began; began="$(date +%s)"
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    # The gateway's own shutdown is capped at 10 s; past 15, it is killed.
    for _ in $(seq 1 60); do kill -0 "${gateway_pid}" 2>/dev/null || break; sleep 0.25; done
    kill -9 "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
    unset gateway_pid
  fi
  # Only when something still answers on the port: lsof can take minutes on a busy machine, so the lookup is
  # skipped when the gateway is gone, and given 5 seconds when it isn't.
  if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:${GATEWAY_PORT}/health" 2>/dev/null; then
    PORT_LISTENERS_TIMEOUT=5 stop_port_listeners "${GATEWAY_PORT}"
  fi
  local took=$(( $(date +%s) - began ))
  [[ "${took}" -lt 5 ]] || echo "time: stopping the gateway took ${took} s"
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

SMOKE_STARTED="$(date +%s)"
start_gateway() {
  echo "time: $1 at $(( $(date +%s) - SMOKE_STARTED )) s"
  echo "--- gateway start $1" >>"${GATEWAY_LOG}"
  NODE_OPTIONS="--import ${PROJECT_ROOT}/scripts/route-ollama-cloud.mjs" ./scripts/start-gateway.sh >>"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf --max-time 2 "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.25; done
  echo "the gateway did not start" >&2; tail -n 30 "${GATEWAY_LOG}" >&2; exit 1
}
ADMIN=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
# Every API response is kept for E.
post() { local status; status="$(curl -s --max-time 30 -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1")"; cat "${BODY}" >>"${RESPONSES}"; echo >>"${RESPONSES}"; echo "${status}"; }
get() { curl -s --max-time 30 "${ADMIN[@]}" "${BASE}$1" | tee -a "${RESPONSES}"; echo >>"${RESPONSES}"; }
# input_of <provider> <model>: the model's input in models.json as JSON, "unset", or "absent".
input_of() { node -e 'const fs=require("fs"); if(!fs.existsSync(process.argv[1])){console.log("absent");process.exit(0)} const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); const m=(c.providers[process.argv[2]]?.models??[]).find((x)=>x.id===process.argv[3]); console.log(!m?"absent":m.input===undefined?"unset":JSON.stringify(m.input))' "${MODELS_JSON}" "$1" "$2"; }
# api_input_of <model id>: what GET /admin/models says the model takes.
api_input_of() { get /admin/models | node -e 'let s="";process.stdin.on("data",(d)=>s+=d).on("end",()=>{const b=JSON.parse(s); const m=(b.models??[]).find((x)=>x.id===process.argv[1]); console.log(!m?"absent":m.input===undefined?"unset":JSON.stringify(m.input))})' "$1"; }
# shows <path> <model> [auth]: how many requests the stub got at the path for the model (with that auth: key, other, null).
shows() { node -e 'const [p,m,a]=process.argv.slice(1); const n=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((e)=>e.path===p&&e.model===m&&(a===undefined||String(e.auth)===a)).length; console.log(n)' "$@"; }
# keyed_shows: how many /api/show requests carried any Authorization header, and for which models.
keyed_shows() { node -e 'const e=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((x)=>/api\/show$/.test(x.path??"")&&x.auth!==null); console.log(e.length+":"+e.map((x)=>x.model+"="+x.auth).sort().join(","))'; }
# hits <path>: how many requests reached the path, whatever the model.
hits() { node -e 'console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((x)=>x.path===process.argv[1]).length)' "$1"; }
# hits_like <regex>: how many requests reached a path matching it.
hits_like() { node -e 'const r=new RegExp(process.argv[1]); console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((x)=>r.test(x.path??"")).length)' "$1"; }
# input_count <provider> <id regex> <input json>: how many of the provider's models matching the regex have that input.
input_count() { node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const r=new RegExp(process.argv[3]); console.log((c.providers[process.argv[2]]?.models??[]).filter((m)=>r.test(m.id)&&JSON.stringify(m.input)===process.argv[4]).length)' "${MODELS_JSON}" "$1" "$2" "$3"; }
# first_auth <model>: the Authorization of the first /api/show request for the model (key, other, null, none).
first_auth() { node -e 'const e=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).find((x)=>x.path==="/api/show"&&x.model===process.argv[1]); console.log(e?String(e.auth):"none")' "$1"; }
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
# A gate, not a check: without the router, the next request would go to the real ollama.com.
grep -qx loaded "${ROUTE_LOG}" || { echo "FAIL [R0] the fetch router is not loaded in the gateway; stopping before any request" >&2; exit 1; }
pass R0 "the fetch router is loaded in the gateway"
check A0 "advanced settings are granted (registering a provider needs them)" is "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200
check A0 "the key is stored as a secret" is "$(post /admin/secrets/ollama-cloud.key "{\"value\":\"${CLOUD_KEY}\"}")" 200
mark_stub
check A1 "registering Ollama Cloud from its listing answers 200" is "$(post /admin/providers/ollama-cloud '{"secret":"ollama-cloud.key"}')" 200 || true
grep -qE '"ok": *true' "${BODY}" || echo "registration answered: $(head -c 300 "${BODY}" | sed "s/${CLOUD_KEY}/<key>/g")" >&2
check A2 "registration records deepseek-v4.1-flash as reading images" is "$(input_of ollama-cloud deepseek-v4.1-flash)" '["text","image"]'
check A3 "registration records gpt-oss:120b as text only" is "$(input_of ollama-cloud gpt-oss:120b)" '["text"]'
check A4 "GET /admin/models gives deepseek-v4.1-flash image input" is "$(api_input_of ollama-cloud/deepseek-v4.1-flash)" '["text","image"]'
check A5 "GET /admin/models gives gpt-oss:120b text only" is "$(api_input_of ollama-cloud/gpt-oss:120b)" '["text"]'
check A6 "registration's first lookup carries no Authorization header" is "$(first_auth deepseek-v4.1-flash):$(first_auth gpt-oss:120b):$(first_auth needs-key)" "null:null:null"
check A7 "registration sends the key only on the single retry of the three models that answered 401 or 403" is "$(keyed_shows)" "3:needs-key-403=key,needs-key-redirect=key,needs-key=key"
check A10 "registration records needs-key-403, answered on the keyed retry after a 403, as reading images" is "$(input_of ollama-cloud needs-key-403)" '["text","image"]'
check A8 "registration records needs-key, answered on the keyed retry after a 401, as reading images" is "$(input_of ollama-cloud needs-key)" '["text","image"]'
check A9 "registration asks fail-500 once, with no key (no retry for a 500)" is "$(shows /api/show fail-500):$(shows /api/show fail-500 null)" "1:1"
for model in fail-500 fail-badjson fail-redirect fail-hang; do
  check G1 "registration records nothing for ${model}, whose lookup failed" is "$(input_of ollama-cloud "${model}")" unset
done
check G5 "a redirect is never followed (registration)" is "$(hits /redirected/api/show)" 0
check G7 "a keyed retry that is redirected never resends the key, and records nothing (registration)" is "$(hits /redirected-keyed/api/show):$(input_of ollama-cloud needs-key-redirect)" "0:unset"
stop_gateway

# B, C, F, G, H, I. An install registered without the flags, as before this change: the key it already holds
# (as registration stores it), no input anywhere, plus a model whose input was set on the host, and a local
# Ollama registered before #295.
CLOUD_MODELS='[{"id":"deepseek-v4.1-flash"},{"id":"gpt-oss:120b"},{"id":"needs-key"},{"id":"needs-key-403"},{"id":"needs-key-redirect"},{"id":"race-model"},{"id":"host-set","input":["text"]},{"id":"fail-500"},{"id":"fail-badjson"},{"id":"fail-redirect"},{"id":"fail-hang"}]'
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
check B4 "the start-up lookups to Ollama Cloud carry no Authorization header" is "$(first_auth deepseek-v4.1-flash):$(first_auth gpt-oss:120b):$(first_auth needs-key)" "null:null:null"
check B5 "at start, the key goes only on the single retry of the three models that answered 401 or 403" is "$(keyed_shows)" "3:needs-key-403=key,needs-key-redirect=key,needs-key=key"
check B7 "at start, needs-key-403, answered on the keyed retry after a 403, is recorded as reading images" is "$(input_of ollama-cloud needs-key-403)" '["text","image"]'
check B6 "at start, needs-key, answered on the keyed retry after a 401, is recorded as reading images" is "$(input_of ollama-cloud needs-key)" '["text","image"]'
check G5 "a redirect is never followed (start)" is "$(hits /redirected/api/show)" 0
check G7 "a keyed retry that is redirected never resends the key, and records nothing (start)" is "$(hits /redirected-keyed/api/show):$(input_of ollama-cloud needs-key-redirect)" "0:unset"
check G6 "at start, fail-500 is asked once, with no key (no retry for a 500)" is "$(shows /api/show fail-500):$(shows /api/show fail-500 null)" "1:1"
check C1 "a model with an input set on the host is not asked" is "$(shows /api/show host-set)" 0
check C2 "a model with an input set on the host keeps it" is "$(input_of ollama-cloud host-set)" '["text"]'
for model in fail-500 fail-badjson fail-redirect fail-hang; do
  check G2 "at start, nothing is recorded for ${model}, whose lookup failed" is "$(input_of ollama-cloud "${model}")" unset
done
check H2 "each start-up lookup has its own limit (the hanging one is dropped well before the provider's)" node -e 'const e=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).find((x)=>x.event==="hang-closed"); process.exit(e&&e.heldMs<6500?0:1)'
check H3 "the start-up check logs counts for the unanswered models" grep -qE 'model capabilities at start: ollama-cloud: 4 of 10 recorded \(3 read images; 2 answered without a key, 2 with the key after a 401 or 403\); 0 not chat models \(nothing to record\); 6 unanswered, failed or not written' "${GATEWAY_LOG}"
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
check G3 "the next start asks again about a model whose lookup failed" is "$(shows /api/show fail-500 null)" 1
check G4 "the next start doesn't ask about a model already recorded" is "$(shows /api/show deepseek-v4.1-flash)" 0
stop_gateway

# D. An Ollama Cloud entry at another address is never asked. A refused key source (#476) or a gateway
# credential as the key: the keyless lookups still run, and no key is sent on the retry.
D_MODELS='[{"id":"deepseek-v4.1-flash"},{"id":"needs-key"}]'
start_d() { # start_d <id> <apiKey json> <baseUrl> [local entry json]
  set_models '{"ollama-cloud":'"$(cloud_entry "$2" "$3" "${D_MODELS}")"''"${4:+,\"ollama\":$4}"'}'
  mark_stub
  local before; before="$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}" || true)"
  start_gateway "$1"
  for _ in $(seq 1 80); do [[ "$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}")" -gt "${before}" ]] && break; sleep 0.25; done
}
start_d D1 "\"${CLOUD_KEY}\"" "http://127.0.0.1:${STUB_PORT}/v1" '{"name":"Ollama (local)","baseUrl":"http://example.com/v1","api":"openai-completions","apiKey":"ollama","models":[{"id":"llava-local"}]}'
for _ in $(seq 1 40); do grep -qF "isn't a local server's" "${GATEWAY_LOG}" && break; sleep 0.25; done
check D5 "a local Ollama entry at a public address: not asked, nothing recorded, and the log says why" bash -c '[[ "$(grep -c example.com "$1")" == 0 ]] && grep -qF "1 model(s) with no recorded input not asked (its address isn'"'"'t a local server'"'"'s)" "$2"' _ "${ROUTE_LOG}" "${GATEWAY_LOG}"
check D5 "a local Ollama entry at a public address keeps no input" is "$(input_of ollama llava-local)" unset
check D1 "an Ollama Cloud entry whose address isn't Ollama Cloud's: not asked" is "$(node -e 'console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((e)=>/api\/show$/.test(e.path??"")).length)')" 0
check D1 "an Ollama Cloud entry whose address isn't Ollama Cloud's: nothing recorded" is "$(input_of ollama-cloud deepseek-v4.1-flash)" unset
check D1 "an Ollama Cloud entry whose address isn't Ollama Cloud's: the log says why, in counts" grep -qF "2 model(s) with no recorded input not asked (its address isn't Ollama Cloud's)" "${GATEWAY_LOG}"
stop_gateway
run_d_key() { # run_d_key <id> <label> <apiKey json> <reason>
  start_d "$1" "$3" "${CLOUD_URL}"
  check "$1" "$2: the keyless lookup still records deepseek-v4.1-flash" is "$(input_of ollama-cloud deepseek-v4.1-flash)" '["text","image"]'
  check "$1" "$2: needs-key is not retried with any key and stays unset" is "$(keyed_shows):$(input_of ollama-cloud needs-key)" "0::unset"
  check "$1" "$2: the log says the key wasn't used, and why" grep -qF "the key wasn't used ($4)" "${GATEWAY_LOG}"
  stop_gateway
}
run_d_key D2 "an Ollama Cloud key source refused by the policy (it names the gateway token's variable)" "\"\$SMOKE_GW_TOKEN\"" "its key source is refused or can't be resolved"
run_d_key D3 "an Ollama Cloud key that is the gateway's own token" "\"${SMOKE_GW_TOKEN}\"" "its key carries a gateway credential"

# K1. A key the service refuses: three models answer 401 without it and with it. The key is sent once for
# the provider, then not again.
D_MODELS_SAVED="${D_MODELS}"
D_MODELS='[{"id":"deepseek-v4.1-flash"},{"id":"bad-key-1"},{"id":"bad-key-2"},{"id":"bad-key-3"}]'
start_d K1 "\"${CLOUD_KEY}\"" "${CLOUD_URL}"
check K1 "a key the service refuses is sent once for the provider, not once for each model" is "$(keyed_shows | cut -d: -f1):$(hits_like 'api/show$')" "1:5"
check K1 "the keyless answer is still recorded and the refused models stay unset" is "$(input_of ollama-cloud deepseek-v4.1-flash):$(input_of ollama-cloud bad-key-1):$(input_of ollama-cloud bad-key-2):$(input_of ollama-cloud bad-key-3)" '["text","image"]:unset:unset:unset'
stop_gateway

# K2. Once the key is accepted, the remaining keyed retries don't wait for each other: 12 models answer
# only with the key, each in 1.5 s. One at a time that is 18 s and most would miss the 8-second limit;
# after the first answer, the rest of each batch go together and all 12 finish in about 4.5 s.
D_MODELS='['"$(for i in $(seq 0 11); do printf '%s{"id":"slow-keyed-%d"}' "$([[ $i -gt 0 ]] && echo ,)" "$i"; done)"']'
start_d K2 "\"${CLOUD_KEY}\"" "${CLOUD_URL}"
check K2 "after the key is accepted, the rest are retried together: all 12 slow keyed models recorded inside the limit" is "$(input_count ollama-cloud '^slow-keyed-' '["text"]'):$(node -e 'console.log(require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse).filter((x)=>x.path==="/api/show"&&/^slow-keyed-/.test(x.model??"")&&x.auth==="key").length)')" "12:12"
stop_gateway

# K3. A 403 on one model after the key was accepted for another refuses only that model: needs-key
# accepts the key first, plan-403 then answers 403 even with it, and the late-key models (asked after
# that) are still retried with the key and recorded.
D_MODELS='[{"id":"needs-key"},{"id":"plan-403"},{"id":"late-key-1"},{"id":"late-key-2"},{"id":"late-key-3"}]'
start_d K3 "\"${CLOUD_KEY}\"" "${CLOUD_URL}"
check K3 "a 403 on one model after the key was accepted doesn't stop the key for the rest" is "$(input_count ollama-cloud '^late-key-' '["text"]'):$(input_of ollama-cloud needs-key):$(input_of ollama-cloud plan-403)" '3:["text","image"]:unset'
stop_gateway
D_MODELS="${D_MODELS_SAVED}"

# D8. A key that is a command, allowed by the host flag: never run at start (it would run synchronously).
MARKER="${TEMP_RUNTIME}/command-ran"
export MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1
run_d_key D8 "an Ollama Cloud key that is a command (allowed by the host flag)" "\"!touch ${MARKER}; printf ${CLOUD_KEY}\"" "its key is a command, which isn't run at start"
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES
check D8 "the key command never ran at start" bash -c '[[ ! -e "$1" ]]' _ "${MARKER}"

# D6. A models.json that doesn't parse: nothing checked, nothing written, the gateway answers.
printf '{ "providers": { not json\n' >"${MODELS_JSON}"
BEFORE_SUM="$(shasum -a 256 "${MODELS_JSON}")"
mark_stub
start_gateway D6
wait_log "models.json can't be read, so nothing was checked" || true
check D6 "a models.json that doesn't parse: the log says so, nothing is asked or rewritten" bash -c 'grep -qF "models.json can'"'"'t be read, so nothing was checked" "$1" && [[ "$(shasum -a 256 "$2")" == "$3" ]]' _ "${GATEWAY_LOG}" "${MODELS_JSON}" "${BEFORE_SUM}"
check D6 "a models.json that doesn't parse: no lookup at all" is "$(hits_like 'api/show$')" 0
stop_gateway

# D7. models.json is a link: the lookups run, the answers are not written, and the link stays a link.
REAL_MODELS="${TEMP_RUNTIME}/models.real.json"
rm -f "${MODELS_JSON}"
PROVIDERS='{"ollama-cloud":'"$(cloud_entry "\"${CLOUD_KEY}\"" "${CLOUD_URL}" '[{"id":"deepseek-v4.1-flash"}]')"'}' node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({providers: JSON.parse(process.env.PROVIDERS)}, null, 2) + "\n", {mode: 0o600})' "${REAL_MODELS}"
ln -s "${REAL_MODELS}" "${MODELS_JSON}"
mark_stub
before_d7="$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}" || true)"
start_gateway D7
for _ in $(seq 1 80); do [[ "$(grep -c 'model capabilities at start: ollama-cloud' "${GATEWAY_LOG}")" -gt "${before_d7}" ]] && break; sleep 0.25; done
check D7 "models.json as a link is not rewritten: still a link, the target unchanged, and the log says why" bash -c '[[ -L "$1" ]] && grep -qF "the answers weren'"'"'t written (models.json is a link)" "$2"' _ "${MODELS_JSON}" "${GATEWAY_LOG}"
check D7 "models.json as a link: the target keeps no input" is "$(input_of ollama-cloud deepseek-v4.1-flash)" unset
stop_gateway
rm -f "${MODELS_JSON}"

# H4-H6. The per-provider limit (17 models that each answer in 3 s, in batches of 8: the third batch, at
# 6 s or later, is stopped at 8 s) and the 100-model cap (a local Ollama with 106 models: only the first 100 are asked).
SLOW='['"$(for i in $(seq 0 16); do printf '%s{"id":"slow-%d"}' "$([[ $i -gt 0 ]] && echo ,)" "$i"; done)"']'
CAP='[{"id":"embed-local"}'"$(for i in $(seq 0 104); do printf ',{"id":"cap-%d"}' "$i"; done)"']'
set_models '{"ollama-cloud":'"$(cloud_entry "\"${CLOUD_KEY}\"" "${CLOUD_URL}" "${SLOW}")"',"ollama":{"name":"Ollama (local)","baseUrl":"'"${LOCAL_URL}"'","api":"openai-completions","apiKey":"ollama","models":'"${CAP}"'}}'
mark_stub
before_h4="$(grep -c 'model capabilities at start: ollama:' "${GATEWAY_LOG}" || true)"
start_gateway H4
for _ in $(seq 1 120); do [[ "$(grep -c 'model capabilities at start: ollama:' "${GATEWAY_LOG}")" -gt "${before_h4}" ]] && break; sleep 0.25; done
# Measured on the stub's own clock, so a busy gateway start can't move it: from the provider's first request
# to the moment the last dropped request was cut. With the 8-second limit that is about 8 s (at least 7.5);
# a shorter limit cuts the second batch earlier, a longer one lets the third batch finish (no cut at all).
H4_GAP="$(node -e 'const e=require("fs").readFileSync(process.env.STUB_LOG,"utf8").trim().split("\n").filter(Boolean).map(JSON.parse); const first=Math.min(...e.filter((x)=>x.path==="/api/show"&&/^slow-/.test(x.model??"")).map((x)=>x.at)); const cuts=e.filter((x)=>x.event==="slow-cut").map((x)=>x.at); console.log(cuts.length&&Number.isFinite(first)?((Math.max(...cuts)-first)/1000).toFixed(2):"none")')"
echo "H4: first slow request to the last cut: ${H4_GAP} s"
check H4 "the 8-second provider limit, on the stub's clock: the last cut comes 7.5 to 12 s after the first request, and the third batch is stopped" bash -c '[[ "$1" == unset && "$2" != none ]] && awk -v g="$2" "BEGIN { exit !(g >= 7.5 && g < 12) }"' _ "$(input_of ollama-cloud slow-16)" "${H4_GAP}"
check H5 "at most 100 models of a provider are asked" is "$(hits /local/api/show)" 100
check H6 "an embedding model is counted apart in the log, not as unanswered" grep -qE 'model capabilities at start: ollama: 99 of 106 recorded \(0 read images; 99 answered without a key, 0 with the key after a 401 or 403\); 1 not chat models \(nothing to record\); 6 unanswered' "${GATEWAY_LOG}"
stop_gateway

# E. The key is in no log and no API response. (The stub logs only whether the key matched.)
check E1 "the key is not in the gateway log" not_contains "${GATEWAY_LOG}" "${CLOUD_KEY}"
check E2 "the key is not in any API response" not_contains "${RESPONSES}" "${CLOUD_KEY}"
check E3 "the key is not in the admin audit log" not_contains "${TEMP_RUNTIME}/mindstone/admin/audit.jsonl" "${CLOUD_KEY}"
check E4 "the fetch router sent nothing past loopback but Ollama Cloud's address" not_contains "${ROUTE_LOG}" "blocked"
check E6 "requests to Ollama Cloud were routed to the stub" grep -q '^routed /api/show' "${ROUTE_LOG}"
echo "time: end at $(( $(date +%s) - SMOKE_STARTED )) s"
check E5 "the start-up log lines have counts, not addresses" bash -c '! grep "model capabilities at start" "$1" | grep -qE "https?://|127\.0\.0\.1"' _ "${GATEWAY_LOG}"

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} assertion(s) failed" >&2
  echo "--- gateway log (tail)" >&2; tail -n 20 "${GATEWAY_LOG}" >&2
  exit 1
fi
echo "PASS: Ollama Cloud vision: registration and the start-up check record image input from /api/show at the fixed address only, asked with no key and retried once with the key only after a 401 or 403; failed lookups record nothing and are asked again; the check never holds /health; host changes made meanwhile are kept; the key is in no log or response"
