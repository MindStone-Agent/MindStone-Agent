#!/usr/bin/env bash
# The memory step on a native install (#411): the gateway runs with no Ollama variable at all (as install.sh
# and the journey harness start it), the Ollama provider is set up at a private-network address in guided
# setup, and every embed goes to that address:
#   - the memory Test reaches the provider's Ollama: the stub receives the embed request, a missing model is
#     reported as missing, the download goes there, and the Test then passes
#   - doctor's embedding probe and a chat turn's indexing embed there too
#   - a failed Test names the address and the cause, in the answer, the audit entry and the gateway log
# Nothing answers on Ollama's default port in this smoke (scripts/guard-ollama-default-port.mjs, loaded into
# the gateway): a developer's own Ollama can't make a wrong address pass, and no request reaches a real model.
# The provider's address, 192.168.255.254, belongs to no machine; the guard delivers requests for it to the
# stub on loopback, so the gateway sees the registered address and the stub receives the request.
# The step with a provider named pull-not-found.local goes through the guard too, to the stopped stub's port,
# so nothing is looked up on the network (an mDNS name would be). Last, the Test with an embedder address the
# host set that carries a secret, in several forms: it appears in none of the answer, the audit entry and the log.
# Binds gateway port base+125 and the stub on base+126 (offsets no other branch's smoke uses); serialize per smoke protocol. No model, synthetic tokens.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-memory-embed-native.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 125))"
STUB_PORT="$((SMOKE_PORT_BASE + 126))"
PROVIDER_HOST="192.168.255.254:${STUB_PORT}"
PROVIDER_URL="http://${PROVIDER_HOST}/v1"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== Memory embeddings on a native install smoke test (#411) =="
[[ "${SMOKE_SKIP_BUILD:-}" == 1 ]] || npm run build:mindstone

STUB_LOG="${TEMP_RUNTIME}/stub.log"
GUARD_LOG="${TEMP_RUNTIME}/guard.log"
GATEWAY_LOG="${TEMP_RUNTIME}/gateway.log"
: > "${STUB_LOG}"
: > "${GUARD_LOG}"
TOKEN="memory-embed-native-smoke-token"
ADMIN_TOKEN="memory-embed-native-smoke-admin-token"
# The native gateway's environment: nothing but the basics and its runtime (run-journey.sh's msa_env); no
# OLLAMA_*, EMBEDDER_*, proxy or NODE_OPTIONS variable.
NATIVE_ENV=(env -i HOME="${TEMP_RUNTIME}/home" PATH="${PATH}" LANG=en_US.UTF-8 TERM=dumb TMPDIR="${TEMP_RUNTIME}/tmp"
  MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/runtime" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
  NATIVE_SMOKE_TOKEN="${TOKEN}" NATIVE_SMOKE_ADMIN_TOKEN="${ADMIN_TOKEN}"
  OLLAMA_GUARD_LOG="${GUARD_LOG}" OLLAMA_GUARD_ROUTE="${PROVIDER_HOST}=127.0.0.1:${STUB_PORT},pull-not-found.local:${STUB_PORT}=127.0.0.1:${STUB_PORT}")
mkdir -p "${TEMP_RUNTIME}/home" "${TEMP_RUNTIME}/tmp"
"${NATIVE_ENV[@]}" bash -c './scripts/init-runtime.sh' >"${TEMP_RUNTIME}/init.log" 2>&1
DATA="${TEMP_RUNTIME}/runtime/mindstone"
# Pi's agent directory is named in the config, away from the environment's default: every reader has to
# take it from the config, as the provider step writes there.
AGENT_DIR="${TEMP_RUNTIME}/runtime/pi-agent-from-config" CONFIG="${DATA}/config.json" node -e '
const fs = require("fs"), file = process.env.CONFIG, c = JSON.parse(fs.readFileSync(file, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "NATIVE_SMOKE_TOKEN" }, admin: { tokenEnv: "NATIVE_SMOKE_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "native" }, pi: { agentDir: process.env.AGENT_DIR } };
delete c.memory;
fs.writeFileSync(file, JSON.stringify(c, null, 2) + "\n");'

STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_MISSING="mxbai-embed-large" node scripts/stub-ollama-embed.mjs >"${TEMP_RUNTIME}/stub.out" 2>&1 &
stub_pid=$!
"${NATIVE_ENV[@]}" bash -c 'source scripts/env.sh; exec node --import ./scripts/guard-ollama-default-port.mjs packages/mindstone-gateway/dist/main.js' >"${GATEWAY_LOG}" 2>&1 &
gateway_pid=$!
BASE="http://127.0.0.1:${GATEWAY_PORT}"
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start: $(tail -20 "${GATEWAY_LOG}")" >&2; exit 1; }
curl -sf "http://127.0.0.1:${STUB_PORT}/api/tags" >/dev/null || { echo "the stub didn't start: $(cat "${TEMP_RUNTIME}/stub.out")" >&2; exit 1; }
: > "${STUB_LOG}"

BODY="${TEMP_RUNTIME}/body.json"
ADMIN=(-H "Authorization: Bearer ${TOKEN}" -H "x-mindstone-admin-token: ${ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
get() { curl -s -m 70 -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
post() { curl -s -m 70 -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
patch() { curl -s -m 70 -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d "$2" "${BASE}/admin/config/$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || { echo "${label}: expected HTTP ${want}, got ${got}: $(cat "${BODY}")" >&2; exit 1; }; }
field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); let v=b; for (const k of process.argv[2].split(".")) v=v?.[k]; console.log(typeof v==="object"?JSON.stringify(v):String(v))' "${BODY}" "$1"; }
fail() { echo "FAIL $1" >&2; echo "  stub requests: $(tr '\n' ';' < "${STUB_LOG}")" >&2; echo "  guard: $(tr '\n' ';' < "${GUARD_LOG}")" >&2; exit 1; }
pass() { echo "PASS $1"; }
stub_embeds() { grep -c "^request POST /v1/embeddings $1" "${STUB_LOG}" || true; }

# --- 1. Guided setup's provider step, at a private-network address.
expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"
expect "$(post /admin/providers/ollama "{\"baseUrl\":\"${PROVIDER_URL}\"}")" 200 "the provider step"
grep -q '^request GET /v1/models' "${STUB_LOG}" || fail "the provider step should list the models at the stub"
grep -q "${PROVIDER_URL}" "${TEMP_RUNTIME}/runtime/pi-agent-from-config/models.json" || fail "the provider should be saved in the agent directory the config names"
pass "the provider step registers Ollama at ${PROVIDER_URL} (the stub listed its models)"

# --- 2. The memory Test with a model that Ollama doesn't have: missing, at the provider's address.
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:mxbai-embed-large"}')" 200 "the memory Test (a missing model)"
[[ "$(field ok)" == false && "$(field missingModel)" == true ]] || fail "a missing model should be reported as missing: $(cat "${BODY}")"
[[ "$(stub_embeds mxbai-embed-large)" == 1 ]] || fail "the memory Test should embed at the provider's address: $(cat "${BODY}")"
[[ "$(field error)" == "${PROVIDER_URL}/embeddings answered HTTP 404 (model \"mxbai-embed-large\" not found, try pulling it first)" ]] || fail "the Test should name the address and Ollama's answer: $(cat "${BODY}")"
pass "the memory Test embeds at the provider's address, and a missing model is reported as missing with the address"

# --- 3. The download goes to the same Ollama; the Test then passes.
expect "$(post /admin/memory/pull '{"model":"mxbai-embed-large"}')" 200 "downloading the model"
[[ "$(field ok)" == true ]] || fail "the download should succeed: $(cat "${BODY}")"
grep -q '^request POST /api/pull mxbai-embed-large' "${STUB_LOG}" || fail "the download should go to the provider's Ollama"
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:mxbai-embed-large"}')" 200 "the memory Test after the download"
[[ "$(field ok)" == true && "$(field dimensions)" == 8 ]] || fail "the Test should pass after the download: $(cat "${BODY}")"
pass "the download goes to the provider's Ollama, and the Test then passes"

# --- 4. Saved: doctor's probe and a chat turn's indexing embed at the same address.
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "the memory Test (nomic-embed-text)"
[[ "$(field ok)" == true ]] || fail "the Test with nomic-embed-text should pass: $(cat "${BODY}")"
expect "$(patch memory '{"embeddingProvider":"ollama:nomic-embed-text","vectorStore":"sqlite-vec","autoRecall":true}')" 200 "saving memory"
before="$(stub_embeds nomic-embed-text)"
expect "$(get /admin/doctor)" 200 "doctor"
node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).report;
const live = r.checks.find((c) => c.id === "memory.embedding.live");
if (!live || live.severity !== "pass" || !live.detail.endsWith(`@ ${process.argv[2]}`)) { console.error("doctor: " + JSON.stringify(live)); process.exit(1); }' "${BODY}" "${PROVIDER_URL}" || fail "doctor's embedding probe should pass at the provider's address"
[[ "$(stub_embeds nomic-embed-text)" -gt "${before}" ]] || fail "doctor's probe should reach the stub"
pass "doctor's embedding probe passes at the provider's address"
before="$(stub_embeds nomic-embed-text)"
code="$(curl -s -m 70 -o "${BODY}" -w '%{http_code}' -X POST -H "Authorization: Bearer ${TOKEN}" -H 'content-type: application/json' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-conversation-id: native-embed' \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Remember that the boat is called KESTREL."}]}' "${BASE}/v1/chat/completions")"
[[ "${code}" == 200 ]] || fail "the chat turn failed (${code}): $(cat "${BODY}")"
for _ in $(seq 1 40); do [[ "$(stub_embeds nomic-embed-text)" -gt "${before}" ]] && break; sleep 0.25; done
[[ "$(stub_embeds nomic-embed-text)" -gt "${before}" ]] || fail "the chat turn should be embedded at the provider's address: $(grep -iE 'embed|recall' "${GATEWAY_LOG}" | tail -3)"
pass "a chat turn is embedded at the provider's address"

# --- 5. A failed Test names the address and the cause, in the answer, the audit entry and the log.
kill "${stub_pid}" >/dev/null 2>&1 || true
wait "${stub_pid}" >/dev/null 2>&1 || true
stub_pid=""
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "the memory Test with Ollama down"
want="couldn't reach ${PROVIDER_URL}/embeddings (connection refused: nothing is listening at that address; ECONNREFUSED)"
[[ "$(field ok)" == false && "$(field missingModel)" == false && "$(field error)" == "${want}" ]] || fail "the Test should name the address and the cause: $(cat "${BODY}")"
node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((e) => e.action === "memory_checked");
const last = lines.at(-1), first = lines[0];
if (last.ok !== false || last.url !== `${process.argv[2]}/embeddings` || last.error !== process.argv[3]) { console.error("the last audit entry: " + JSON.stringify(last)); process.exit(1); }
if (first.ok !== false || !String(first.error).includes("answered HTTP 404")) { console.error("the first audit entry: " + JSON.stringify(first)); process.exit(1); }
if (lines.some((e) => e.ok === true && ("error" in e || e.url !== `${process.argv[2]}/embeddings`))) { console.error("a passing entry: " + JSON.stringify(lines)); process.exit(1); }' "${DATA}/admin/audit.jsonl" "${PROVIDER_URL}" "${want}" || fail "the audit entries should carry the address, and the cause when the Test fails"
grep -qF "[mindstone] memory check of ollama:nomic-embed-text failed: ${want}" "${GATEWAY_LOG}" || fail "the gateway log should have the failure with its cause: $(grep -i 'memory check' "${GATEWAY_LOG}" | tail -3)"
pass "a failed Test names the address and the cause, in the answer, the audit entry and the gateway log"

# The missing-model offer reads Ollama's own answer, never the address: a provider whose host name has
# "pull" and "not found" in it, unreachable, is not a missing model. (Registered with its model list, since
# nothing answers there to list them.)
# (The body is built first: bash 3.2 brace-expands a comma inside braces in "$(… "…")".)
moved="$(printf '{"baseUrl":"http://pull-not-found.local:%s/v1","models":["llama3.2:3b"]}' "${STUB_PORT}")"
expect "$(post /admin/providers/ollama "${moved}")" 200 "moving the provider to another address"
grep -q "pull-not-found.local" "${TEMP_RUNTIME}/runtime/pi-agent-from-config/models.json" || fail "the provider should have moved: $(cat "${BODY}")"
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "the memory Test at the moved address"
[[ "$(field ok)" == false && "$(field missingModel)" == false && "$(field error)" == "couldn't reach http://pull-not-found.local:${STUB_PORT}/v1/embeddings ("* ]] || fail "an unreachable address is not a missing model, whatever its name: $(cat "${BODY}")"
pass "the missing-model offer reads Ollama's answer, not the address (a host named pull-not-found.local, unreachable)"

# --- 6. Nothing went to Ollama's default port.
if grep -q '^blocked ' "${GUARD_LOG}"; then fail "a request went to Ollama's default port: $(grep '^blocked ' "${GUARD_LOG}" | head -3)"; fi
grep -q "^routed http://${PROVIDER_HOST}/v1/embeddings" "${GUARD_LOG}" || fail "the embeds should have gone to the provider's address"
pass "no request went to Ollama's default port; the embeds went to the provider's address"
grep -q "^routed http://pull-not-found.local:${STUB_PORT}/v1/embeddings" "${GUARD_LOG}" || fail "the .local provider's embed should have gone through the guard, with no lookup"

# --- 7. An embedder address the host set that carries a secret, in several forms (the last is covered by the
# gateway's own mask alone). The secret appears in none of the Test's answer, the audit entry and the gateway
# log. Nothing listens there.
SECRET="memoryembednativesecret0123456789"
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
gateway_pid=""
for address in "http://127.0.0.1:${STUB_PORT}/v1?${SECRET}" "smoke-admin:${SECRET}@127.0.0.1:${STUB_PORT}/v1" 'http:\\smoke-user:'"${SECRET}@127.0.0.1:${STUB_PORT}/v1" "http://127.0.0.1:${STUB_PORT}/key/${SECRET}/v1"; do
  SHAPE_LOG="${TEMP_RUNTIME}/gateway-shape.log"
  "${NATIVE_ENV[@]}" EMBEDDER_BASE_URL="${address}" bash -c 'source scripts/env.sh; exec node --import ./scripts/guard-ollama-default-port.mjs packages/mindstone-gateway/dist/main.js' >"${SHAPE_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "the memory Test at a secret-carrying address"
  [[ "$(field ok)" == false ]] || fail "the Test should fail with nothing listening: $(cat "${BODY}")"
  tail -1 "${DATA}/admin/audit.jsonl" > "${TEMP_RUNTIME}/audit-last.json"
  grep -q '"memory_checked"' "${TEMP_RUNTIME}/audit-last.json" || fail "no audit entry for the Test"
  for where in "${BODY}" "${TEMP_RUNTIME}/audit-last.json" "${SHAPE_LOG}"; do
    if grep -qF "${SECRET}" "${where}"; then fail "the secret in the address reached $(basename "${where}"): $(grep -F "${SECRET}" "${where}" | head -2)"; fi
  done
  grep -q 'memory check of ollama:nomic-embed-text failed' "${SHAPE_LOG}" || fail "the failure wasn't logged"
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  gateway_pid=""
done
pass "the memory Test shows no credentials from the embedder address in its answer, the audit entry or the log"

echo "Memory embeddings on a native install smoke test passed."
