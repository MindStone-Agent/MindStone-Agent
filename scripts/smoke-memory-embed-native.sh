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
# so nothing is looked up on the network (an mDNS name would be). Then the Test with embedder addresses the
# host set, in several forms: each is shown masked in the answer, the audit entry and the log. Last, a gateway
# with OLLAMA_BASE_URL set and OLLAMA_API_KEY exported in env.local: its embeds carry no Authorization, and with
# EMBEDDER_API_KEY exported too, they carry one (the stub logs only whether the header came). Then memory's openai:
# embedder with no key (#753), at the stub with STUB_REQUIRE_AUTH=1: the memory Test and both doctors name the
# variables the key is read from, and with no address (OpenAI's own) nothing is sent. OPENAI_API_KEY reaches no embed
# request at the stub's address, and OPENAI_BASE_URL in env.local gets nothing: the Test, the doctor and a chat turn's
# index update send no request anywhere.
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

STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_MISSING="mxbai-embed-large,moved-embed" STUB_PULL_REDIRECT="moved-embed" node scripts/stub-ollama-embed.mjs >"${TEMP_RUNTIME}/stub.out" 2>&1 &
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

# A download whose answer is a redirect isn't followed from a saved provider address, as its embeds aren't.
expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:moved-embed"}')" 200 "the memory Test (a model whose download redirects)"
[[ "$(field missingModel)" == true ]] || fail "moved-embed should be reported missing: $(cat "${BODY}")"
expect "$(post /admin/memory/pull '{"model":"moved-embed"}')" 200 "downloading a model whose download redirects"
[[ "$(field ok)" == false ]] || fail "a redirected download should fail: $(cat "${BODY}")"
if grep -q '^request POST /moved/' "${STUB_LOG}"; then fail "the download followed a redirect from a saved provider address"; fi
pass "a download isn't redirected away from a saved provider address"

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

# --- 7. Embedder addresses the host set, in 26 forms (the table below: user names and passwords, path segments,
# queries and fragments, spelled several ways). Each is shown masked in the Test's answer, the audit entry and
# the gateway log, and the Test still names the host. Nothing listens there. Each gateway also runs a chat
# turn, whose recall index update embeds at that address and fails: its line shows the address masked too
# (every caller of the embedder gets the same error text).
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
gateway_pid=""
PORT="${STUB_PORT}" GATEWAY_PORT="${GATEWAY_PORT}" TEMP_RUNTIME="${TEMP_RUNTIME}" DATA="${DATA}" GUARD_LOG="${GUARD_LOG}" PROVIDER_HOST="${PROVIDER_HOST}" TOKEN="${TOKEN}" ADMIN_TOKEN="${ADMIN_TOKEN}" node <<'NODE' || fail "an embedder address wasn't shown masked"
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const P = process.env.PORT, T = process.env.TEMP_RUNTIME, BASE = `http://127.0.0.1:${process.env.GATEWAY_PORT}`;
const S = "SECRETTOKEN0123456789abcdef";
// [name, address, the parts the masked address must not show]
const shapes = [
  ["userinfo, percent-encoded", `http://smokeuser:p%40${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["IPv6 with userinfo", `http://smokeuser:${S}@[::1]:${P}/v1`, [S, "smokeuser"]],
  ["fragment with a name", `http://127.0.0.1:${P}/v1#token=${S}`, [S]],
  ["fragment alone", `http://127.0.0.1:${P}/v1#${S}`, [S]],
  ["upper-case scheme", `HTTP://smokeuser:${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["one slash, long", `http:/smokeuser:${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["one slash, short", `http:/smokeuser:hunter2@127.0.0.1:${P}/v1`, ["hunter2", "smokeuser"]],
  ["backslashes, short", `http:\\\\smokeuser:hunter2@127.0.0.1:${P}/v1`, ["hunter2", "smokeuser"]],
  ["https backslashes, short", `https:\\\\smokeuser:pa55wd@127.0.0.1:${P}/v1`, ["pa55wd", "smokeuser"]],
  ["a tab in the password", `http://smokeuser:SECRETPARTONE\tSECRETPARTTWO@127.0.0.1:${P}/v1`, ["SECRETPARTONE", "SECRETPARTTWO", "smokeuser"]],
  ["a line break in the query", `http://127.0.0.1:${P}/v1?k=SECRETPARTONE\nSECRETPARTTWO`, ["SECRETPARTONE", "SECRETPARTTWO"]],
  ["an apostrophe in the password", `http://smokeuser:abc'${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["a double quote in the password", `http://smokeuser:abc"${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["a < in the password", `http://smokeuser:abc<${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["a space in the password", `http://smokeuser:abc ${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["a short password", `http://smokeuser:hunter2@127.0.0.1:${P}/v1`, ["hunter2", "smokeuser"]],
  ["a path token, 23 letters", `http://127.0.0.1:${P}/t/abcdefghijklmnopqrstuvw/v1`, ["abcdefghijklmnopqrstuvw"]],
  ["a path token, 20 digits", `http://127.0.0.1:${P}/t/12345678901234567890/v1`, ["12345678901234567890"]],
  ["a path token, 15 letters and digits", `http://127.0.0.1:${P}/key/a1b2c3d4e5f6g7h/v1`, ["a1b2c3d4e5f6g7h"]],
  ["a path token, 33 characters", `http://127.0.0.1:${P}/key/memoryembednativesecret0123456789/v1`, ["memoryembednativesecret0123456789"]],
  ["a long address, a token after 120 characters", `http://127.0.0.1:${P}/${"a".repeat(120)}/${S}/v1`, ["SECRETTOK", S]],
  ["no scheme, userinfo", `smokeuser:${S}@127.0.0.1:${P}/v1`, [S, "smokeuser"]],
  ["no scheme, short", `smokeuser:hunter2@127.0.0.1:${P}/v1`, ["hunter2", "smokeuser"]],
  ["a bare short query", `http://127.0.0.1:${P}/v1?abc123`, ["abc123"]],
  ["an @ in the path", `http://127.0.0.1:${P}/v1/@x`, []],
  ["a query with a model name", `http://127.0.0.1:${P}/v1?model=nomic-embed-text`, []],
];
const env = (address) => ({ HOME: `${T}/home`, PATH: process.env.PATH, LANG: "en_US.UTF-8", TERM: "dumb", TMPDIR: `${T}/tmp`,
  MINDSTONE_AGENT_RUNTIME_DIR: `${T}/runtime`, MINDSTONE_AGENT_GATEWAY_PORT: process.env.GATEWAY_PORT,
  NATIVE_SMOKE_TOKEN: process.env.TOKEN, NATIVE_SMOKE_ADMIN_TOKEN: process.env.ADMIN_TOKEN,
  OLLAMA_GUARD_LOG: process.env.GUARD_LOG, OLLAMA_GUARD_ROUTE: `${process.env.PROVIDER_HOST}=127.0.0.1:${P}`, EMBEDDER_BASE_URL: address });
const headers = { Authorization: `Bearer ${process.env.TOKEN}`, "x-mindstone-admin-token": process.env.ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
(async () => {
  let failed = 0;
  for (const [name, address, secrets] of shapes) {
    const logFile = `${T}/gateway-shape.log`;
    const out = fs.openSync(logFile, "w");
    const gateway = spawn("bash", ["-c", "source scripts/env.sh; exec node --import ./scripts/guard-ollama-default-port.mjs packages/mindstone-gateway/dist/main.js"], { env: env(address), stdio: ["ignore", out, out] });
    for (let i = 0; i < 60; i += 1) {
      try { if ((await fetch(`${BASE}/health`)).ok) break; } catch {}
      await sleep(250);
    }
    const answer = await (await fetch(`${BASE}/admin/memory/check`, { method: "POST", headers, body: JSON.stringify({ embeddingProvider: "ollama:nomic-embed-text" }) })).json();
    const turn = await fetch(`${BASE}/v1/chat/completions`, { method: "POST", headers: { ...headers, "x-mindstone-conversation-id": `native-shape-${shapes.findIndex(([n]) => n === name)}` }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: "Remember that the boat is called KESTREL." }] }) });
    await turn.text();
    for (let i = 0; i < 40 && !fs.readFileSync(logFile, "utf8").includes("recall index update failed"); i += 1) await sleep(250);
    gateway.kill();
    await new Promise((resolve) => gateway.on("exit", resolve));
    fs.closeSync(out);
    const audit = JSON.parse(fs.readFileSync(`${process.env.DATA}/admin/audit.jsonl`, "utf8").trim().split("\n").at(-1));
    const log = fs.readFileSync(logFile, "utf8");
    const outputs = { answer: JSON.stringify(answer) + String(answer.error), audit: JSON.stringify(audit) + String(audit.url) + String(audit.error), log };
    const leaks = secrets.flatMap((secret) => Object.entries(outputs).filter(([, text]) => text.includes(secret)).map(([where]) => `${where}`));
    const named = answer.ok === false && typeof answer.error === "string" && (answer.error.includes("127.0.0.1") || answer.error.includes("[::1]") || answer.error.includes("not shown")) && audit.action === "memory_checked" && /memory check of ollama:nomic-embed-text failed/.test(log);
    const indexed = turn.status === 200 && /\[mindstone\] recall index update failed: /.test(log);
    if (leaks.length || !named || !indexed) {
      failed += 1;
      console.error(`FAIL ${name}: ${leaks.length ? `shown unmasked in ${[...new Set(leaks)].join(", ")}` : !named ? "the Test didn't fail naming its address, or wasn't audited or logged" : `the chat turn (HTTP ${turn.status}) logged no recall index update failure`}`);
    }
  }
  process.exit(failed ? 1 : 0);
})();
NODE
pass "the embedder address is shown masked: the Test's answer, the audit entry, the log, and a chat turn's recall index line (26 forms)"

# --- 8. A native gateway with OLLAMA_BASE_URL set (an address the host set) and keys exported in env.local, read
# through scripts/env.sh as a real gateway reads them. The memory Test and a chat turn's index update embed at
# the stub, which logs whether each request had an Authorization header. OLLAMA_API_KEY alone: none has one.
# With EMBEDDER_API_KEY exported too: each has one (the control, so the first run can fail). The doctor shows
# memory.embedding.ollamaApiKey in the first run (proof the gateway got OLLAMA_API_KEY) and not in the second.
HOST_SET_URL="http://127.0.0.1:${STUB_PORT}/v1"
keyed_run() {
  local label="$1" lines="$2" turn="$3" warning="$4"
  printf '%s\n' "${lines}" > "${TEMP_RUNTIME}/runtime/env.local"
  chmod 600 "${TEMP_RUNTIME}/runtime/env.local"
  : > "${STUB_LOG}"
  STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_LOG_AUTH=1 node scripts/stub-ollama-embed.mjs >"${TEMP_RUNTIME}/stub.out" 2>&1 &
  stub_pid=$!
  "${NATIVE_ENV[@]}" OLLAMA_BASE_URL="${HOST_SET_URL}" bash -c 'source scripts/env.sh; exec node --import ./scripts/guard-ollama-default-port.mjs packages/mindstone-gateway/dist/main.js' >"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start (${label}): $(tail -20 "${GATEWAY_LOG}")" >&2; exit 1; }
  for _ in $(seq 1 20); do curl -sf "http://127.0.0.1:${STUB_PORT}/api/tags" >/dev/null 2>&1 && break; sleep 0.25; done
  expect "$(post /admin/memory/check '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "the memory Test (${label})"
  [[ "$(field ok)" == true ]] || fail "the memory Test at ${HOST_SET_URL} should pass (${label}): $(cat "${BODY}")"
  local before
  before="$(stub_embeds nomic-embed-text)"
  code="$(curl -s -m 70 -o "${BODY}" -w '%{http_code}' -X POST -H "Authorization: Bearer ${TOKEN}" -H 'content-type: application/json' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: ${turn}" \
    -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Remember that the boat is called KESTREL."}]}' "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || fail "the chat turn failed (${label}, ${code}): $(cat "${BODY}")"
  for _ in $(seq 1 40); do [[ "$(stub_embeds nomic-embed-text)" -gt "${before}" ]] && break; sleep 0.25; done
  [[ "$(stub_embeds nomic-embed-text)" -gt "${before}" ]] || fail "the chat turn should be embedded at ${HOST_SET_URL} (${label}): $(grep -iE 'embed|recall' "${GATEWAY_LOG}" | tail -3)"
  expect "$(get /admin/doctor)" 200 "doctor (${label})"
  node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).report;
const shown = r.checks.some((c) => c.id === "memory.embedding.ollamaApiKey");
if (shown !== (process.argv[2] === "shown")) { console.error(`memory.embedding.ollamaApiKey: expected ${process.argv[2]}, ids: ${r.checks.map((c) => c.id).join(" ")}`); process.exit(1); }' "${BODY}" "${warning}" || fail "the doctor's Ollama key warning should be ${warning} (${label})"
  kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""
  kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; stub_pid=""
}
embed_lines() { grep '^request POST /v1/embeddings ' "${STUB_LOG}" || true; }
# How many embed lines don't end in $1 (grep -c reads its whole input, so no early exit under pipefail).
embed_lines_without() { embed_lines | grep -vc " $1\$" || true; }
keyed_run "OLLAMA_API_KEY only" 'export OLLAMA_API_KEY="memory-embed-native-fake-cloud-key"' native-keys-1 shown
[[ "$(embed_lines | wc -l | tr -d ' ')" -ge 2 ]] || fail "the Test and the turn should each embed (OLLAMA_API_KEY only): $(embed_lines | tr '\n' ';')"
if [[ "$(embed_lines_without auth=none)" != 0 ]]; then fail "an embed request carried Authorization with only OLLAMA_API_KEY exported: $(embed_lines | tr '\n' ';')"; fi
keyed_run "EMBEDDER_API_KEY too" "$(printf '%s\n%s' 'export OLLAMA_API_KEY="memory-embed-native-fake-cloud-key"' 'export EMBEDDER_API_KEY="memory-embed-native-fake-embedder-key"')" native-keys-2 hidden
[[ "$(embed_lines | wc -l | tr -d ' ')" -ge 2 ]] || fail "the Test and the turn should each embed (EMBEDDER_API_KEY too): $(embed_lines | tr '\n' ';')"
if [[ "$(embed_lines_without auth=present)" != 0 ]]; then fail "an embed request had no Authorization with EMBEDDER_API_KEY exported: $(embed_lines | tr '\n' ';')"; fi
pass "a native gateway with OLLAMA_BASE_URL set and OLLAMA_API_KEY exported in env.local: the memory Test and a chat turn's index update send no Authorization; with EMBEDDER_API_KEY also exported, they send it"

# --- 9. Memory's openai: embedder with no key (#753), through a native gateway started with scripts/env.sh, at the
# stub with STUB_REQUIRE_AUTH=1 (an embed request with no Authorization is answered 401). With OPENAI_API_KEY in the
# start environment (env.sh removes it) or no key at all, the memory Test, the Console's doctor and the CLI's doctor
# say which variables the key is read from; with EMBEDDER_API_KEY the same stub gets the key and the Test passes. With
# OPENAI_API_KEY kept (MSA_ALLOW_HOST_PROVIDER_ENV=1, or an exported env.local line), the stub's address, which isn't
# OpenAI's own, still gets no key. With no key and no embedder address (OpenAI's own), nothing is sent. With
# OPENAI_BASE_URL at the stub and no EMBEDDER_BASE_URL, nothing is sent at all. Fake keys only; they appear in no
# answer, audit entry, log or doctor output.
OPENAI_SPEC="openai:text-embedding-3-small"
STUB_URL="http://127.0.0.1:${STUB_PORT}/v1"
FAKE_OPENAI_KEY="sk-753-native-fake-openai-key-0123456789"
FAKE_EMBEDDER_KEY="sk-753-native-fake-embedder-key-0123456789"
NO_KEY_FIX="on the Docker stack, in gateway.env in the stack's folder (~/.mindstone-stack by default), then run docker compose up -d gateway there; on a native install, as an export line in env.local in the runtime folder (.runtime by default), then restart the gateway."
BODY_OPENAI="memory's OpenAI embedder reads its key from EMBEDDER_API_KEY, then OPENAI_API_KEY, and neither has a value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If you set OPENAI_API_KEY for the gateway, it didn't reach the embedder. The gateway removes hosted provider keys when it starts, unless MSA_ALLOW_HOST_PROVIDER_ENV=1. Set EMBEDDER_API_KEY: ${NO_KEY_FIX}"
BODY_COMPAT="memory's OpenAI-compatible embedder reads its key only from EMBEDDER_API_KEY, which has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s), and never reads OPENAI_API_KEY. If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}"
BODY_OPENAI_ELSEWHERE="memory's OpenAI embedder reads its key only from EMBEDDER_API_KEY at an address other than OpenAI's own, and reads OPENAI_API_KEY only for OpenAI's own address. EMBEDDER_API_KEY has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}"
BODY_OPENAI_BASE_URL="memory's OpenAI embedder doesn't read OPENAI_BASE_URL, which is set to an address other than OpenAI's own, so nothing is sent. To embed at that address, set it in EMBEDDER_BASE_URL (and its key, if it needs one, in EMBEDDER_API_KEY): ${NO_KEY_FIX} To embed at OpenAI's own address, remove OPENAI_BASE_URL."
F1="nothing was sent to https://api.openai.com/v1/embeddings (OpenAI's own address) because there is no key: ${BODY_OPENAI}"
F3="${STUB_URL}/embeddings answered HTTP 401 (missing API key). No key was sent: ${BODY_OPENAI_ELSEWHERE}"
F4="${STUB_URL}/embeddings answered HTTP 401 (missing API key). No key was sent: ${BODY_COMPAT}"
SEEN="${TEMP_RUNTIME}/section9-seen.txt"
: > "${SEEN}"
# Start the stub (key required) and a gateway: $1 the label, $2 env.local's lines (none when empty), then the start
# environment's extra variables.
openai_start() {
  local label="$1" lines="$2"
  shift 2
  if [[ -n "${lines}" ]]; then printf '%s\n' "${lines}" > "${TEMP_RUNTIME}/runtime/env.local"; chmod 600 "${TEMP_RUNTIME}/runtime/env.local"; else rm -f "${TEMP_RUNTIME}/runtime/env.local"; fi
  : > "${STUB_LOG}"
  : > "${GUARD_LOG}"
  STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_LOG_AUTH=1 STUB_REQUIRE_AUTH=1 node scripts/stub-ollama-embed.mjs >"${TEMP_RUNTIME}/stub.out" 2>&1 &
  stub_pid=$!
  "${NATIVE_ENV[@]}" "$@" bash -c 'source scripts/env.sh; exec node --import ./scripts/guard-ollama-default-port.mjs packages/mindstone-gateway/dist/main.js' >"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start (${label}): $(tail -20 "${GATEWAY_LOG}")" >&2; exit 1; }
  for _ in $(seq 1 20); do curl -sf "http://127.0.0.1:${STUB_PORT}/api/tags" >/dev/null 2>&1 && break; sleep 0.25; done
  : > "${STUB_LOG}"
}
openai_stop() {
  cat "${GATEWAY_LOG}" >> "${SEEN}"
  kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""
  kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; stub_pid=""
}
# The memory Test of $1: the answer is kept for the value check.
openai_test() { expect "$(post /admin/memory/check "{\"embeddingProvider\":\"$1\"}")" 200 "the memory Test ($1)"; cat "${BODY}" >> "${SEEN}"; }
# The stub's embed lines for model $1 (all of them: the auth mark included).
embeds_of() { grep "^request POST /v1/embeddings $1 " "${STUB_LOG}" || true; }
all_embeds() { grep -c '^request POST /v1/embeddings ' "${STUB_LOG}" || true; }
# The Console's doctor: memory.embedding.live has severity $1 and, for a warning, the detail $2 exactly (for a pass,
# a detail ending at the stub's address).
console_doctor() {
  expect "$(get /admin/doctor)" 200 "doctor ($3)"
  cat "${BODY}" >> "${SEEN}"
  node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).report;
const live = r.checks.find((c) => c.id === "memory.embedding.live");
const [severity, detail, stub] = process.argv.slice(2);
const good = live && live.severity === severity && (severity === "warn" ? live.detail === detail : live.detail.endsWith(`@ ${stub}`));
if (!good) { console.error("memory.embedding.live: " + JSON.stringify(live)); process.exit(1); }' "${BODY}" "$1" "$2" "${STUB_URL}" || fail "N$3: the Console's doctor should show memory.embedding.live as $1"
}
# The Console's doctor: memory.embedding.openaiApiKey is a warning titled $1 (with the detail $2 exactly, when given),
# or absent when $1 is "absent".
openai_key_check() {
  expect "$(get /admin/doctor)" 200 "doctor ($3)"
  cat "${BODY}" >> "${SEEN}"
  node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).report;
const found = r.checks.find((c) => c.id === "memory.embedding.openaiApiKey");
const [title, detail] = process.argv.slice(2);
const good = title === "absent" ? !found : found && found.severity === "warn" && found.title === title && (!detail || found.detail === detail);
if (!good) { console.error("memory.embedding.openaiApiKey: " + JSON.stringify(found)); process.exit(1); }' "${BODY}" "$1" "$2" || fail "N$3: the Console's doctor should show memory.embedding.openaiApiKey as $1"
}
answer_is() { [[ "$(field ok)" == false && "$(field missingModel)" == false && "$(field error)" == "$1" ]]; }

# N1 (Run A): OPENAI_API_KEY in the start environment, which env.sh removes (it isn't read at the stub's address
# either way). Memory is saved as openai: here, so the doctors probe it.
openai_start "N1" "" OPENAI_API_KEY="${FAKE_OPENAI_KEY}" EMBEDDER_BASE_URL="${STUB_URL}"
openai_test "${OPENAI_SPEC}"
answer_is "${F3}" || fail "N1 the memory Test with OPENAI_API_KEY removed by env.sh should name the variables: $(cat "${BODY}")"
[[ "$(embeds_of text-embedding-3-small)" == "request POST /v1/embeddings text-embedding-3-small auth=none" && "$(all_embeds)" == 1 ]] || fail "N1 the stub should get one keyless request"
# The audit keeps a string's first 200 characters and an ellipsis, as it does for every entry.
node -e '
const last = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((e) => e.action === "memory_checked").at(-1);
if (last.ok !== false || last.embeddingProvider !== process.argv[2] || last.error !== `${process.argv[3].slice(0, 200)}…`) { console.error("the last audit entry: " + JSON.stringify(last)); process.exit(1); }' "${DATA}/admin/audit.jsonl" "${OPENAI_SPEC}" "${F3}" || fail "N1 the audit entry should carry the same text, capped at 200 characters as every audit string is"
grep -qxF "[mindstone] memory check of ${OPENAI_SPEC} failed: ${F3}" "${GATEWAY_LOG}" || fail "N1 the gateway log should have the same text: $(grep -i 'memory check' "${GATEWAY_LOG}" | tail -2)"
# (The body is built first: bash 3.2 brace-expands a comma inside braces in "$(… "…")".)
saved="$(printf '{"embeddingProvider":"%s","vectorStore":"sqlite-vec","autoRecall":true}' "${OPENAI_SPEC}")"
expect "$(patch memory "${saved}")" 200 "saving memory as openai:"
[[ "$(field ok)" == true ]] || fail "N1 saving memory as openai: failed: $(cat "${BODY}")"
console_doctor warn "${F3}" 1
pass "N1 (Run A) OPENAI_API_KEY removed by env.sh: the memory Test, its audit entry, the log and the Console's doctor name the variables; the stub got one keyless request"
# N5: the same gateway, the Test with openai-compatible:.
: > "${STUB_LOG}"
openai_test "openai-compatible:e5"
answer_is "${F4}" || fail "N5 the memory Test with openai-compatible: should name EMBEDDER_API_KEY only: $(cat "${BODY}")"
[[ "$(embeds_of e5)" == "request POST /v1/embeddings e5 auth=none" && "$(all_embeds)" == 1 ]] || fail "N5 the stub should get one keyless request"
pass "N5 openai-compatible: with no key: the memory Test names EMBEDDER_API_KEY only; one keyless request"
# N6: the same start environment, the CLI's doctor through scripts/mindstone (the shape of
# docker compose exec gateway ./scripts/mindstone doctor). The port guard is loaded into it too.
"${NATIVE_ENV[@]}" OPENAI_API_KEY="${FAKE_OPENAI_KEY}" EMBEDDER_BASE_URL="${STUB_URL}" NODE_OPTIONS="--import=${PROJECT_ROOT}/scripts/guard-ollama-default-port.mjs" \
  bash -c './scripts/mindstone doctor' >"${TEMP_RUNTIME}/cli-doctor.out" 2>&1 || true
cat "${TEMP_RUNTIME}/cli-doctor.out" >> "${SEEN}"
CLI_OUT="$(sed $'s/\x1b\\[[0-9;]*m//g' "${TEMP_RUNTIME}/cli-doctor.out")"
[[ "${CLI_OUT}" == *"[warn] memory.embedding.live: "* && "${CLI_OUT}" == *"${F3}"* ]] || fail "N6 the CLI's doctor should show the same text: $(grep -A1 'memory.embedding' "${TEMP_RUNTIME}/cli-doctor.out")"
pass "N6 the CLI's doctor through scripts/mindstone shows the same text"
openai_stop

# N2: EMBEDDER_API_KEY: the stub gets the key, and the Test passes (the control: the same stub accepts a key).
openai_start "N2" "" EMBEDDER_API_KEY="${FAKE_EMBEDDER_KEY}" EMBEDDER_BASE_URL="${STUB_URL}"
openai_test "${OPENAI_SPEC}"
[[ "$(field ok)" == true && "$(field dimensions)" == 8 ]] || fail "N2 the memory Test with EMBEDDER_API_KEY should pass: $(cat "${BODY}")"
[[ "$(embeds_of text-embedding-3-small)" == "request POST /v1/embeddings text-embedding-3-small auth=present" && "$(all_embeds)" == 1 ]] || fail "N2 the stub should get one request with the key"
console_doctor pass "" 2
pass "N2 EMBEDDER_API_KEY: the Test passes with the key sent, and the doctor passes"
openai_stop

# N3: no key at all: the same text as N1, character for character.
openai_start "N3" "" EMBEDDER_BASE_URL="${STUB_URL}"
openai_test "${OPENAI_SPEC}"
answer_is "${F3}" || fail "N3 the memory Test with no key should be N1's text: $(cat "${BODY}")"
[[ "$(embeds_of text-embedding-3-small)" == "request POST /v1/embeddings text-embedding-3-small auth=none" && "$(all_embeds)" == 1 ]] || fail "N3 the stub should get one keyless request"
console_doctor warn "${F3}" 3
pass "N3 no key: the Test and the doctor give N1's text exactly; one keyless request"
openai_stop

# N4: OPENAI_API_KEY with MSA_ALLOW_HOST_PROVIDER_ENV=1: env.sh keeps it, and it isn't sent to the stub's address.
# The doctor's memory.embedding.openaiApiKey warning is the proof the gateway has it.
openai_start "N4" "" OPENAI_API_KEY="${FAKE_OPENAI_KEY}" MSA_ALLOW_HOST_PROVIDER_ENV=1 EMBEDDER_BASE_URL="${STUB_URL}"
openai_test "${OPENAI_SPEC}"
answer_is "${F3}" || fail "N4 the memory Test with OPENAI_API_KEY kept should send no key to the stub's address: $(cat "${BODY}")"
[[ "$(embeds_of text-embedding-3-small)" == "request POST /v1/embeddings text-embedding-3-small auth=none" && "$(all_embeds)" == 1 ]] || fail "N4 the stub should get one keyless request"
console_doctor warn "${F3}" 4
openai_key_check "Memory's OpenAI embedder doesn't send OPENAI_API_KEY to this address" "memory's OpenAI embedder embeds at ${STUB_URL} and OPENAI_API_KEY is set. At an address other than OpenAI's own, the embedder reads its key only from EMBEDDER_API_KEY, which has no value: set EMBEDDER_API_KEY if this endpoint needs a key. OPENAI_API_KEY is sent only to OpenAI's own address." 4
pass "N4 OPENAI_API_KEY with MSA_ALLOW_HOST_PROVIDER_ENV=1: the stub's address gets no key, and the Test and the doctor say so"
openai_stop

# N4b: OPENAI_API_KEY as an export line in env.local, no MSA_ALLOW_HOST_PROVIDER_ENV: it reaches the gateway (the
# doctor's warning says so), and the stub's address gets no key.
openai_start "N4b" "export OPENAI_API_KEY=\"${FAKE_OPENAI_KEY}\"" EMBEDDER_BASE_URL="${STUB_URL}"
openai_test "${OPENAI_SPEC}"
answer_is "${F3}" || fail "N4b the memory Test with OPENAI_API_KEY exported in env.local should send no key to the stub's address: $(cat "${BODY}")"
[[ "$(embeds_of text-embedding-3-small)" == "request POST /v1/embeddings text-embedding-3-small auth=none" && "$(all_embeds)" == 1 ]] || fail "N4b the stub should get one keyless request"
console_doctor warn "${F3}" 4b
openai_key_check "Memory's OpenAI embedder doesn't send OPENAI_API_KEY to this address" "" 4b
pass "N4b OPENAI_API_KEY exported in env.local: the stub's address gets no key, and the Test and the doctor say so"
openai_stop

# N7: no key and no embedder address (OpenAI's own): nothing is sent, to the stub or to OpenAI.
openai_start "N7" ""
openai_test "${OPENAI_SPEC}"
answer_is "${F1}" || fail "N7 the memory Test at OpenAI's own address with no key should send nothing and name the variables: $(cat "${BODY}")"
console_doctor warn "${F1}" 7
[[ "$(all_embeds)" == 0 ]] || fail "N7 the stub got an embed request"
if grep -q 'api\.openai\.com' "${GUARD_LOG}"; then fail "N7 a request went to OpenAI's address: $(grep 'api\.openai\.com' "${GUARD_LOG}" | head -2)"; fi
pass "N7 no key at OpenAI's own address: nothing is sent, and the Test and the doctor name the variables"
openai_stop

# N8: OPENAI_BASE_URL exported in env.local at the stub, no EMBEDDER_BASE_URL and no key (with a key, a Test that
# went to OpenAI's address would leave the machine). Nothing is sent anywhere: the memory Test, the doctor and a chat
# turn's index update all stop and say why.
openai_start "N8" "export OPENAI_BASE_URL=\"${STUB_URL}\""
openai_test "${OPENAI_SPEC}"
answer_is "${BODY_OPENAI_BASE_URL}" || fail "N8 the memory Test with OPENAI_BASE_URL set should send nothing and name the fix: $(cat "${BODY}")"
console_doctor warn "${BODY_OPENAI_BASE_URL}" 8
openai_key_check "Memory's OpenAI embedder doesn't read OPENAI_BASE_URL" "${BODY_OPENAI_BASE_URL}" 8
code="$(curl -s -m 70 -o "${BODY}" -w '%{http_code}' -X POST -H "Authorization: Bearer ${TOKEN}" -H 'content-type: application/json' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-conversation-id: native-openai-base-url' \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"Remember that the boat is called KESTREL."}]}' "${BASE}/v1/chat/completions")"
[[ "${code}" == 200 ]] || fail "N8 the chat turn failed (${code}): $(cat "${BODY}")"
for _ in $(seq 1 40); do grep -qF "[mindstone] recall index update failed: " "${GATEWAY_LOG}" && break; sleep 0.25; done
grep -qxF "[mindstone] recall index update failed: ${BODY_OPENAI_BASE_URL}" "${GATEWAY_LOG}" || fail "N8 the chat turn's index update should stop with the same text: $(grep -i 'recall index' "${GATEWAY_LOG}" | tail -2)"
[[ "$(all_embeds)" == 0 ]] || fail "N8 the stub got an embed request"
if grep -q '/embeddings' "${GUARD_LOG}"; then fail "N8 an embed request was sent: $(grep '/embeddings' "${GUARD_LOG}" | head -2)"; fi
pass "N8 OPENAI_BASE_URL in env.local: the memory Test, the doctor and a chat turn's index update send nothing anywhere, and name the fix"
openai_stop

cat "${DATA}/admin/audit.jsonl" >> "${SEEN}"
if grep -qF -e "${FAKE_OPENAI_KEY}" -e "${FAKE_EMBEDDER_KEY}" "${SEEN}"; then fail "a fake key appears in an answer, the audit, a log or the doctor's output"; fi
pass "the fake keys appear in no answer, audit entry, gateway log or doctor output (section 9)"

echo "Memory embeddings on a native install smoke test passed."
