#!/usr/bin/env bash
# Mutation check for the memory embedding address and failure text (#411): each rule is broken in a copy of
# the core sources, and scripts/smoke-memory-embed-address.sh must fail on the check named for it. A mutant
# that leaves the smoke green, or fails it only some other way (a crash, another check), fails this check.
# The working tree is never changed: the copy is core's package.json and src in a temporary folder. Core has
# dependencies (micromark since #421), so the copy resolves them as core does in the repo: core's own
# node_modules if it has one, then the workspace root's, both linked, never copied (#575). A copy that can't load
# fails the unmutated run, and this check fails with it. No gateway, no model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-memory-embed-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Memory embedding address mutation check (#411) =="
FILE="packages/mindstone-core/src/memory/embedding.ts"
copy() {
  rm -rf "${WORK}/core"
  mkdir -p "${WORK}/core"
  cp packages/mindstone-core/package.json "${WORK}/core/"
  cp -R packages/mindstone-core/src "${WORK}/core/src"
  # Node looks up from the importing file: ${WORK}/core/node_modules, then ${WORK}/node_modules, as in the repo.
  if [[ -d packages/mindstone-core/node_modules ]]; then ln -s "${PROJECT_ROOT}/packages/mindstone-core/node_modules" "${WORK}/core/node_modules"; fi
  [[ -e "${WORK}/node_modules" ]] || ln -s "${PROJECT_ROOT}/node_modules" "${WORK}/node_modules"
}
run_smoke() { MEMORY_EMBED_CORE="${WORK}/core/src/index.ts" ./scripts/smoke-memory-embed-address.sh >"${WORK}/smoke.log" 2>&1; }

copy
anchors_only || run_smoke || { echo "the unmutated copy fails the smoke:"; tail -20 "${WORK}/smoke.log"; exit 1; }
anchors_only || grep -q '^Memory embedding address smoke test passed.$' "${WORK}/smoke.log" || { echo "the unmutated copy didn't report a pass"; exit 1; }
anchors_only || echo "unmutated copy: smoke passes"

# name @@ text to find in embedding.ts (exactly once; \n is a line break) @@ replacement @@ a check that must fail (the start of its name)
# [@@ the file to mutate, under core's src, when it isn't memory/embedding.ts]
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the registered provider is never read@@  const registered = registeredOllamaBaseUrl(config, env);@@  const registered = undefined as string | undefined;@@native: no variable set
the registered provider comes before OLLAMA_BASE_URL@@  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);@@  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? registeredOllamaBaseUrl(config, env) ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);@@stack: OLLAMA_BASE_URL set
the registered provider comes before the explicit embedder address@@  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);@@  const fromEnv = registeredOllamaBaseUrl(config, env) ?? envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);@@EMBEDDER_BASE_URL wins
a blank OLLAMA_BASE_URL counts as set@@  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);@@  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (env.OLLAMA_BASE_URL !== undefined ? ollamaBaseUrl(env) : undefined);@@a blank OLLAMA_BASE_URL is unset
a registered server root gets no /v1@@  return found ? ollamaBaseUrl({ OLLAMA_BASE_URL: found.baseUrl }) : undefined;@@  return found ? found.baseUrl : undefined;@@a registered server root gets /v1
routing.pi.agentDir is ignored@@  const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv(env).piAgentDir;\n  const found@@  const agentDir = runtimePathsFromEnv(env).piAgentDir;\n  const found@@routing.pi.agentDir is read before
the environment's agent directory is ignored@@  const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv(env).piAgentDir;\n  const found@@  const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv({}).piAgentDir;\n  const found@@the pull route's shape
Ollama Cloud and ollama.com entries are used@@  const found = firstOllamaProvider(readIsolatedModelsConfig(agentDir).config);@@  const found = Object.entries(readIsolatedModelsConfig(agentDir).config.providers ?? {}).map(([providerId, entry]) => ({ providerId, baseUrl: String(entry.baseUrl ?? "") })).find((entry) => /ollama/i.test(entry.providerId));@@only Ollama Cloud registered
a timeout doesn't name the address@@no answer from ${url} within@@no answer within@@no answer in time
the cause's code is dropped (a bare reason)@@  const code = failureCode(cause);@@  const code = undefined as string | undefined;@@refused: the address and the cause
an AggregateError's inner codes aren't read@@  if (Array.isArray(cause.errors)) {@@  if (false && Array.isArray(cause.errors)) {@@describeEmbedFailure: an AggregateError
TLS failures aren't named@@    : code && TLS_FAILURE_CODE.test(code)@@    : false@@https to a plain-http server
an HTTP error doesn't name the address and status@@    return answer ? `${url} answered HTTP ${failure.status} (${answer})` : `${url} answered HTTP ${failure.status}`;@@    return answer || message;@@a model the server doesn't have
a reply that came is reported as unreachable@@  if (failure.unavailable !== true) {@@  if (failure.unavailable === "never") {@@a reply it couldn't use
the HTTP status and text aren't returned (the missing-model offer)@@      ...(typeof status === "number" ? { httpStatus: status, httpMessage: cut(oneLine(maskUrlsInText(redactAnswer(error instanceof Error ? error.message : "")))) } : {}),@@      ...({}),@@a model the server doesn't have
an address inside the error's text isn't masked@@  return text.replace(URL_IN_TEXT, (found) => displayEmbeddingUrl(found));@@  return text;@@an address in the embedder's own error is shown masked
a key the embedder quotes back isn't redacted@@  return known.reduce((result, value) => result.split(value).join("[redacted]"), text);@@  return text;@@the key an embedder quotes back
a host API key goes to a saved provider address@@      ...(target.hostSet ? { apiKey: envValue(env, "EMBEDDER_API_KEY") } : { followRedirects: false }),@@      apiKey: envValue(env, "EMBEDDER_API_KEY"), ...(target.hostSet ? {} : { followRedirects: false }),@@a host API key is never sent to a saved provider address
a redirect from a saved provider address is followed@@ : { followRedirects: false }),@@ : {}),@@a redirect from a saved provider address isn't followed
an address the host set gets no key@@  if (fromEnv) return { baseUrl: fromEnv, hostSet: true };@@  if (fromEnv) return { baseUrl: fromEnv, hostSet: false };@@EMBEDDER_API_KEY goes to an address the host set
an address that isn't http(s) is shown@@  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return UNSHOWN_EMBEDDING_ADDRESS;@@  void UNSHOWN_EMBEDDING_ADDRESS;@@the address is shown masked in the memory Test's error (case 3)
the address is shown as written@@  const shown = `${parsed.protocol}//${userinfo}${parsed.host}${path === "/" ? "" : path}`;@@  const shown = url;@@the address is shown masked in the memory Test's error (case 1)
path segments aren't masked@@segment === "" || SHOWN_PATH_SEGMENTS.has(segment) ? segment : "***"@@segment@@the address is shown masked in the memory Test's error (case 8)
the hidden parts of the address aren't redacted from the embedder's answer@@    ...hiddenAddressParts(config.baseUrl).filter((part) => part.length >= 4),@@@@the parts of the address that aren't shown are redacted from the embedder's own answer
the query isn't among the hidden parts@@    ...`${parsed.search.slice(1)}&${parsed.hash.slice(1)}`.split(/[&=;]/),@@@@the parts of the address that aren't shown are redacted from the embedder's own answer
fetch's message is shown for an unknown error@@code ?? "unknown error"})`;@@code ?? message})`;@@the error text is our own wording
the default address gets no key@@{ baseUrl: DEFAULT_OLLAMA_EMBEDDING_BASE_URL, hostSet: true }@@{ baseUrl: DEFAULT_OLLAMA_EMBEDDING_BASE_URL, hostSet: false }@@the default address gets EMBEDDER_API_KEY
an address with credentials isn't said to have them@@  if (options.credentialsInAddress) return@@  if (options.credentialsInAddress && message === "\u0000") return@@the address is shown masked in the memory Test's error (case 5)
embedTexts throws fetch's own message to its callers@@code ? { code } : {});\n        throw Object.assign(new Error(describeEmbedFailure(@@code ? { code } : {});\n        if (requested) throw Object.assign(error, { unavailable: true });\n        throw Object.assign(new Error(describeEmbedFailure(@@an embed that can't be sent fails in our own wording
the embedder's answer reaches the callers unredacted@@        const answer = typeof message === "string" && message ? oneLine(redactKnown(message, this.#known)) : "";@@        const answer = message ?? "";@@embedTexts' error for an HTTP answer
the embedder's answer is cut before it is redacted@@        const answer = typeof message === "string" && message ? oneLine(redactKnown(message, this.#known)) : "";@@        const answer = message ? oneLine(redactKnown(message.slice(0, 200), this.#known)) : "";@@the address is shown masked when the embedder repeats it (case 9)
the embedder's answer is masked before it is redacted@@        const answer = typeof message === "string" && message ? oneLine(redactKnown(message, this.#known)) : "";@@        const answer = message ? oneLine(redactKnown(maskUrlsInText(message), this.#known)) : "";@@the address is shown masked when the embedder repeats it (case 9)
control characters from the embedder are kept@@  return text.replace(/[\u0000-\u001f\u007f-\u009f]+/g, " ");@@  return text;@@a failed Test is one line
a form-decoded query value isn't among the hidden parts@@...parts.map((part) => decode(part.replace(/\+/g, " ")))@@...[]@@the address is shown masked when the embedder repeats it (case 9)
the shown address and our own words are redacted too@@    const described = cut(message);@@    const described = cut(redactAnswer(message));@@the address as shown keeps its host when a path segment repeats it
fetch's cause is kept whole@@{ cause }), { name: error.name, unavailable: true });@@{ cause: error.cause }), { name: error.name, unavailable: true });@@an address that isn't a valid URL appears nowhere in embedTexts' error or its cause
a reply that isn't JSON is passed on in JSON.parse's words@@throw Object.assign(new Error("the reply isn't JSON"), { name: "SyntaxError" });@@throw error;@@a reply that isn't JSON is said in our own wording
the host-set embedder reads OLLAMA_API_KEY too@@{ apiKey: envValue(env, "EMBEDDER_API_KEY") }@@{ apiKey: envValue(env, "EMBEDDER_API_KEY", "OLLAMA_API_KEY") }@@stack shape: OLLAMA_BASE_URL and OLLAMA_API_KEY set
the host-set embedder reads OLLAMA_API_KEY first@@{ apiKey: envValue(env, "EMBEDDER_API_KEY") }@@{ apiKey: envValue(env, "OLLAMA_API_KEY", "EMBEDDER_API_KEY") }@@EMBEDDER_API_KEY goes to an address the host set
the host-set embedder reads no key@@{ apiKey: envValue(env, "EMBEDDER_API_KEY") }@@{ apiKey: undefined as string | undefined }@@EMBEDDER_API_KEY alone still goes
the host-set embedder reads Ollama Cloud's other variable@@{ apiKey: envValue(env, "EMBEDDER_API_KEY") }@@{ apiKey: envValue(env, "EMBEDDER_API_KEY", "MINDSTONE_OLLAMA_CLOUD_API_KEY") }@@MINDSTONE_OLLAMA_CLOUD_API_KEY is not read
the doctor's address ignores whether the host set it@@  return target.hostSet ? trimTrailingSlash(target.baseUrl) : undefined;@@  return trimTrailingSlash(target.baseUrl);@@doctor: no Ollama key warning at a saved provider address
the doctor's address is given for any embedder@@  if (!spec || spec.split(":")[0].trim() !== "ollama") return undefined;@@  if (!spec) return undefined;@@doctor: no Ollama key warning for openai:
the doctor doesn't read OLLAMA_API_KEY@@    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    if (address && !env.EMBEDDER_API_KEY?.trim()) {@@doctor: no Ollama key warning without OLLAMA_API_KEY@@doctor/doctor.ts
the doctor's Ollama key warning is never added@@    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    if (address && env.OLLAMA_API_KEY === "\u0000" && !env.EMBEDDER_API_KEY?.trim()) {@@doctor: OLLAMA_API_KEY set and memory on ollama:@@doctor/doctor.ts
the doctor's Ollama key warning shows the address as written@@memory embeds with Ollama at ${displayEmbeddingUrl(address)}@@memory embeds with Ollama at ${address}@@doctor: the Ollama key warning shows the address masked@@doctor/doctor.ts
the doctor's Ollama key warning ignores EMBEDDER_API_KEY@@    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    if (address && env.OLLAMA_API_KEY?.trim()) {@@doctor: no Ollama key warning when EMBEDDER_API_KEY is set@@doctor/doctor.ts
the doctor's Ollama key warning takes a blank EMBEDDER_API_KEY as set@@    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY) {@@doctor: no Ollama key warning when EMBEDDER_API_KEY is set@@doctor/doctor.ts
the embedder spec trims a non-string config@@  const configured: unknown = config?.memory?.embeddingProvider;\n  return (typeof configured === "string" ? configured.trim() : "") || envValue(env, "MINDSTONE_EMBEDDING_PROVIDER", "EMBEDDING_PROVIDER");@@  return config?.memory?.embeddingProvider?.trim() || envValue(env, "MINDSTONE_EMBEDDING_PROVIDER", "EMBEDDING_PROVIDER");@@doctor: a non-string memory.embeddingProvider still gives a report
K1 the OpenAI-address check matches a look-alike host@@    return new URL(requested).href === OPENAI_OWN_EMBEDDINGS_URL;@@    return requested.startsWith("https://api.openai.com");@@U3 openai: addresses that only look like OpenAI's
K2 the OpenAI-address check compares only the host (any scheme, any port)@@    return new URL(requested).href === OPENAI_OWN_EMBEDDINGS_URL;@@    return new URL(requested).hostname === "api.openai.com";@@U3 openai: addresses that only look like OpenAI's
K3 a keyless Test is sent to OpenAI's own address@@  if (keyless && openAiOwn) {@@  if (false && keyless && openAiOwn) {@@U1 openai: with no key and no address
K4 every keyless Test is refused, at any address@@  if (keyless && openAiOwn) {@@  if (keyless) {@@U4 openai: with no key at a stub that requires one
K5 the no-key sentence is added though a key was sent@@    const noKeySent = keyless && (status === 401 || status === 403)@@    const noKeySent = (resolved.id === "openai" || resolved.id === "openai-compatible") && (status === 401 || status === 403)@@U7 openai: a key sent and answered 401
K6 the no-key sentence is added on any HTTP status@@    const noKeySent = keyless && (status === 401 || status === 403)@@    const noKeySent = keyless && typeof status === "number"@@U8 openai: no key, answered HTTP 500
K7 a keyless request answered 403 gets no sentence@@    const noKeySent = keyless && (status === 401 || status === 403)@@    const noKeySent = keyless && status === 401@@U9 openai: no key, answered HTTP 403
K8 openai-compatible: gets the openai: text@@  const noKey = resolved.id === "openai"@@  const noKey = resolved.id !== "\u0000"@@U10 openai-compatible: no key at the stub
K9 the no-key sentence is cut with the embedder's answer@@      error: `${described}${noKeySent}`,@@      error: cut(`${message}${noKeySent}`),@@U4 openai: with no key at a stub that requires one
K10 the doctor's live check drops the probe's error@@      check(checks, "warn", "memory.embedding.live", "Embedding provider responds to sample request", options.embeddingProbe.error);@@      check(checks, "warn", "memory.embedding.live", "Embedding provider responds to sample request", "Embedding provider responds to sample request");@@U16 doctor: memory.embedding.live is a warning@@doctor/doctor.ts
K11 the no-key text applies to every embedder@@  const keyless = !resolved.apiKey && (resolved.id === "openai" || resolved.id === "openai-compatible");@@  const keyless = !resolved.apiKey;@@U15 ollama: no key at the stub that requires one
M1 the openai embedder falls back to OPENAI_API_KEY at any address@@      apiKey: envValue(env, "EMBEDDER_API_KEY") ?? (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined),@@      apiKey: envValue(env, "EMBEDDER_API_KEY", "OPENAI_API_KEY"),@@O1 openai:
M2 the openai embedder reads EMBEDDER_API_KEY only at OpenAI's own address@@      apiKey: envValue(env, "EMBEDDER_API_KEY") ?? (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined),@@      apiKey: openAiOwn ? envValue(env, "EMBEDDER_API_KEY", "OPENAI_API_KEY") : undefined,@@O2 openai:
M3 the openai embedder never reads OPENAI_API_KEY@@      apiKey: envValue(env, "EMBEDDER_API_KEY") ?? (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined),@@      apiKey: envValue(env, "EMBEDDER_API_KEY"),@@O3 openai:
M4 OPENAI_API_KEY comes before EMBEDDER_API_KEY at OpenAI's own address@@      apiKey: envValue(env, "EMBEDDER_API_KEY") ?? (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined),@@      apiKey: (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined) ?? envValue(env, "EMBEDDER_API_KEY"),@@O3 openai:
M5 the openai embedder still reads OPENAI_BASE_URL as its address@@envValue(env, "EMBEDDER_BASE_URL") ?? "https://api.openai.com/v1"@@envValue(env, "EMBEDDER_BASE_URL", "OPENAI_BASE_URL") ?? "https://api.openai.com/v1"@@O4b openai:
M6 resolve compares only the host@@    const openAiOwn = isOpenAiOwnEmbeddingsUrl(`${baseUrl}/embeddings`);@@    const openAiOwn = new URL(`${baseUrl}/embeddings`).hostname === "api.openai.com";@@O5 openai:
M7 resolve compares the address as written, not as parsed@@    const openAiOwn = isOpenAiOwnEmbeddingsUrl(`${baseUrl}/embeddings`);@@    const openAiOwn = `${baseUrl}/embeddings` === OPENAI_OWN_EMBEDDINGS_URL;@@O3 openai:
M9 OPENAI_BASE_URL at another address is embedded at OpenAI's own@@    if (legacy !== undefined && envValue(env, "EMBEDDER_BASE_URL") === undefined && !isOpenAiOwnEmbeddingsUrl(`${trimTrailingSlash(legacy)}/embeddings`)) {@@    if (false) {@@O4 openai:
M10 OPENAI_BASE_URL at OpenAI's own address is refused too@@    if (legacy !== undefined && envValue(env, "EMBEDDER_BASE_URL") === undefined && !isOpenAiOwnEmbeddingsUrl(`${trimTrailingSlash(legacy)}/embeddings`)) {@@    if (legacy !== undefined) {@@O4b openai:
M11 the doctor's OpenAI key warning is never added@@    } else if (openai && env.OPENAI_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    } else if (openai && env.OPENAI_API_KEY === "\u0000" && !env.EMBEDDER_API_KEY?.trim()) {@@O7 doctor:@@doctor/doctor.ts
M12 the doctor's OpenAI key warning shows at OpenAI's own address@@  return isOpenAiOwnEmbeddingsUrl(`${resolved.baseUrl}/embeddings`) ? undefined : { refused: false, baseUrl: resolved.baseUrl };@@  return { refused: false, baseUrl: resolved.baseUrl };@@O8 doctor:
M13 the doctor's OpenAI key warning ignores EMBEDDER_API_KEY@@    } else if (openai && env.OPENAI_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    } else if (openai && env.OPENAI_API_KEY?.trim()) {@@O9 doctor:@@doctor/doctor.ts
M14 a keyless 401 at another address gets the text for OpenAI's own address@@No key was sent: ${noKeyElsewhere}@@No key was sent: ${noKey}@@O1 openai:
M15 the OPENAI_BASE_URL text is cut short in the Test@@  if (resolved.unavailable === OPENAI_BASE_URL_NOT_READ) {\n    return { providerId@@  if (false) {\n    return { providerId@@O4 openai:
M16 indexing with OPENAI_BASE_URL set goes to OpenAI's own address@@baseUrl: "", unavailable: OPENAI_BASE_URL_NOT_READ,@@baseUrl: "https://api.openai.com/v1",@@O4i openai:
M17 the doctor's OPENAI_BASE_URL warning is never added@@    if (openai?.refused) {@@    if (false && openai?.refused) {@@O12 doctor:@@doctor/doctor.ts
M18 the doctor's OpenAI key warning shows the address as written@@embeds at ${displayEmbeddingUrl(openai.baseUrl)}@@embeds at ${openai.baseUrl}@@O11 doctor:@@doctor/doctor.ts
M19 the doctor's OpenAI key warning doesn't read OPENAI_API_KEY@@    } else if (openai && env.OPENAI_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {@@    } else if (openai && !env.EMBEDDER_API_KEY?.trim()) {@@O10 doctor:@@doctor/doctor.ts
M20 the OPENAI_BASE_URL refusal ignores EMBEDDER_BASE_URL@@ && envValue(env, "EMBEDDER_BASE_URL") === undefined@@@@O4c openai:
M21 the doctor's OpenAI check is given for any embedder@@  if (!spec || spec.split(":")[0].trim() !== "openai") return undefined;@@  if (!spec) return undefined;@@O13 doctor:
M22 the OPENAI_BASE_URL refusal compares only the host@@!isOpenAiOwnEmbeddingsUrl(`${trimTrailingSlash(legacy)}/embeddings`)@@!(() => { try { return new URL(`${trimTrailingSlash(legacy)}/embeddings`).hostname === "api.openai.com"; } catch { return false; } })()@@O4 openai:
C1 embedTexts sends a key other than the one resolve gives@@          ...(this.#apiKey ? { authorization: `Bearer ${this.#apiKey}` } : {}),@@          ...(this.#apiKey ? { authorization: `Bearer ${this.#apiKey.slice(0, -1)}` } : {}),@@C1 the memory Test and embedTexts send resolve's key
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  name="${line%%@@*}"; rest="${line#*@@}"
  find="${rest%%@@*}"; rest="${rest#*@@}"
  replace="${rest%%@@*}"; expected="${rest#*@@}"
  file="${FILE#packages/mindstone-core/src/}"
  if [[ "${expected}" == *@@* ]]; then file="${expected#*@@}"; expected="${expected%%@@*}"; fi
  copy
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/core/src/${file}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} [$(grep -F "FAIL ${expected}" "${WORK}/smoke.log" | head -1 | cut -c1-110)]"
  else
    echo "NOT KILLED BY NAME: ${name} (expected \"FAIL ${expected}\"): $(grep -E '^FAIL|Error' "${WORK}/smoke.log" | head -2 | cut -c1-200)"
    survivors+=("${name} (not killed by its check)")
  fi
done <<< "${MUTANTS}"
if anchors_only; then anchors_finish memory-embed-address "exactly once"; fi

if (( ${#survivors[@]} )); then
  echo "Memory embedding address mutation check failed: ${#survivors[@]} of ${total}: ${survivors[*]}"
  exit 1
fi
echo "Memory embedding address mutation check passed: all ${total} mutants killed by name."
