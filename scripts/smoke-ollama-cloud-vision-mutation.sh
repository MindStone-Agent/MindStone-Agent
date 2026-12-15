#!/usr/bin/env bash
# Mutation check for smoke:ollama-cloud-vision (#498, #296): each mutant below undoes one part of the fix,
# and the smoke must fail on it with the named assertion. A mutant that doesn't build, or whose built file
# doesn't parse, is an error here, never a kill. Run it alone: it rewrites source files for a moment and
# puts every one back (checked by checksum) when it ends, however it ends.
#   M1  registration's preset gate restored: only the local Ollama is asked              -> A2
#   M2  the key sent on the first lookup                                                 -> A6
#   M3  no check at the gateway's start                                                  -> B1
#   M4  the start-up check runs before the gateway listens (holds /health)               -> H1
#   M5  no per-lookup limit at start (only the provider's)                               -> H2
#   M6  the fixed-address check removed                                                  -> D1
#   M7  the gateway-credential check on the retry key removed                            -> D3
#   M8  a failed lookup recorded as text only                                            -> G2
#   M9  models that already have an input are asked too                                  -> C1
#   M10 an input set on the host during the check is replaced                            -> I2
#   M11 the write keeps only the checked provider (a partial write)                      -> I1
#   M12 no keyed retry at start after a 401                                              -> B6
#   M13 the key in the gateway log                                                       -> E1
#   M14 the key in registration's response                                               -> E2
#   M15 any failed lookup retried with the key, not only a 401 or 403                    -> A9
#   M16 no keyed retry at registration after a 401                                       -> A8
#   M17 redirects followed                                                               -> G5
#   M18 the local-address rule removed                                                   -> D5
#   M19 a command key resolved at start                                                  -> D8
#   M20 a models.json that is a link rewritten                                           -> D7
#   M21 the provider limit raised (8 s to 60 s)                                          -> H4
#   M22 the 100-model cap raised                                                         -> H5
#   M23 embedding models not counted apart                                               -> H6
#   M24 a refused key sent again for every model (the refused-key flag dropped)          -> K1
#   M25 a 403 not retried with the key                                                   -> A10
#   M26 a models.json that doesn't parse not reported                                    -> D6
#   M27 the provider limit cut (8 s to 5 s)                                              -> H4
#   M28 keyed retries kept one at a time after the key is accepted                       -> K2
#   M29 a keyed 401 or 403 refuses the key even after it was accepted                    -> K3
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-ollama-cloud-vision-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
CHECK="packages/mindstone-gateway/src/ollama-capabilities.ts"
CORE_MODELS="packages/mindstone-core/src/provider/local-models.ts"
FILES=("${GATEWAY_INDEX}" "${CHECK}" "${CORE_MODELS}")
BUILT=("packages/mindstone-gateway/dist/index.js" "packages/mindstone-gateway/dist/ollama-capabilities.js" "packages/mindstone-core/dist/provider/local-models.js")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced, so a restored file is always rebuilt.
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { find packages/*/dist -name '*.js' -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
cleanup() {
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sum)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built files differ from the clean build after the run" >&2; exit 1; fi
  rm -rf "${BACKUP}"
}
if anchors_only; then trap 'rm -rf "${BACKUP}"' EXIT; else trap cleanup EXIT; fi

# Replace exactly one occurrence of $2 with $3 in $1 (an error when it occurs zero or several times).
mutate() {
  FILE="$1" OLD="$2" NEW="$3" python3 - <<'PY'
import os, sys
path, old, new = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"]
text = open(path).read()
count = text.count(old)
if count != 1:
    sys.exit(f"mutation anchor found {count} times in {path}: {old!r}")
open(path, "w").write(text.replace(old, new))
PY
}

echo "== Ollama Cloud vision mutation check =="
bash -n scripts/smoke-ollama-cloud-vision.sh
node --check scripts/stub-ollama-cloud-show.mjs
node --check scripts/route-ollama-cloud.mjs
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
anchors_only || echo "-- unmutated: the smoke passes"
anchors_only || SKIP_BUILD=1 ./scripts/smoke-ollama-cloud-vision.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
skipped=0
# ONLY="M3 M15" runs just those mutants (to re-run a few after a change); every other one is put back unrun.
run_mutant() {
  local id="$1" expected="$2"
  if [[ -n "${ONLY:-}" && " ${ONLY} " != *" ${id} "* ]]; then restore; skipped=$((skipped + 1)); return 0; fi
  # The mutant must build and its built files parse: a broken file is not a kill.
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  for file in "${BUILT[@]}"; do node --check "${file}" || { echo "ERROR ${id}: ${file} does not parse" >&2; exit 1; }; done
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-ollama-cloud-vision.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -q "^FAIL \[${expected}\]" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with assertion ${expected}" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id} by $(grep -m1 "^FAIL \[${expected}\]" <<<"${out}" | cut -c1-160)"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}
if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

# (Written as a list so TypeScript doesn't narrow presetId and refuse the cloud test inside the block.)
mutate "${GATEWAY_INDEX}" 'if (presetId === "ollama" || presetId === "ollama-cloud") {' 'if (["ollama"].includes(presetId)) {'
run_mutant M1 A2

mutate "${CORE_MODELS}" '      let response = await ask(id);' '      let response = await ask(id, await keyOnce());'
run_mutant M2 A6

mutate "${GATEWAY_INDEX}" '  void recordOllamaCapabilitiesAtStart();' '  void recordOllamaCapabilitiesAtStart;'
run_mutant M3 B1

mutate "${GATEWAY_INDEX}" '  void recordOllamaCapabilitiesAtStart();' ''
mutate "${GATEWAY_INDEX}" '  const server = createServer((req, res) => {' '  await recordOllamaCapabilitiesAtStart();
  const server = createServer((req, res) => {'
run_mutant M4 H1

mutate "${CHECK}" '        requestTimeoutMs: START_CHECK_REQUEST_MS,' ''
run_mutant M5 H2

mutate "${CHECK}" "    if (trimmed(baseUrl) !== fixed) return { skipped: \"its address isn't Ollama Cloud's\" };" ''
run_mutant M6 D1

mutate "${CHECK}" '      if (deps.carriesGatewayCredential(auth.apiKey)) {
        result.keyNotUsed = "its key carries a gateway credential";
        return undefined;
      }
' ''
run_mutant M7 D3

mutate "${CHECK}" '      for (const id of answer.noVision) inputs.set(id, ["text"]);' '      for (const id of missing) if (!answer.vision.includes(id)) inputs.set(id, ["text"]);'
run_mutant M8 G2

mutate "${CHECK}" ' && typeof model.id === "string" && model.input === undefined)' ' && typeof model.id === "string")'
run_mutant M9 C1

mutate "${CORE_MODELS}" 'model.input === undefined ? inputs.get(model.id) : undefined' 'inputs.get(model.id)'
run_mutant M10 I2

mutate "${CORE_MODELS}" '{ providers: { ...current.config.providers, [providerId]: { ...provider, models } } }' '{ providers: { [providerId]: { ...provider, models } } }'
run_mutant M11 I1

mutate "${CHECK}" '        ...(target.retryKey ? { retryKey: target.retryKey } : {}),' ''
run_mutant M12 B6

mutate "${CHECK}" '      return auth.apiKey;' '      deps.log(`[mindstone] Ollama Cloud key ${auth.apiKey}`);
      return auth.apiKey;'
run_mutant M13 E1

mutate "${GATEWAY_INDEX}" 'sendJson(res, 200, { ok: true, providerId: preset.providerId, modelCount: result.modelCount,' 'sendJson(res, 200, { ok: true, providerId: preset.providerId, key: probeKey, modelCount: result.modelCount,'
run_mutant M14 E2

mutate "${CORE_MODELS}" 'if ((response.status === 401 || response.status === 403) && params.retryKey && !keyRefused) {' 'if (!response.ok && params.retryKey && !keyRefused) {'
run_mutant M15 A9

mutate "${GATEWAY_INDEX}" '...(cloudKey ? { retryKey: async () => cloudKey } : {})' '...({})'
run_mutant M16 A8

mutate "${CORE_MODELS}" '      redirect: "error",' '      redirect: "follow",'
run_mutant M17 G5

mutate "${CHECK}" ' || !deps.isLocalHost(url.hostname)) {' ') {'
run_mutant M18 D5

mutate "${CHECK}" '        if (await deps.keyRunsCommand(providerId)) {' '        if (false && (await deps.keyRunsCommand(providerId))) {'
run_mutant M19 D8

mutate "${CORE_MODELS}" '    if (lstatSync(current.path).isSymbolicLink()) return' '    if (false && lstatSync(current.path).isSymbolicLink()) return'
run_mutant M20 D7

mutate "${CHECK}" 'export const START_CHECK_PROVIDER_MS = 8_000;' 'export const START_CHECK_PROVIDER_MS = 60_000;'
run_mutant M21 H4

mutate "${CORE_MODELS}" 'const OLLAMA_SHOW_MAX = 100;' 'const OLLAMA_SHOW_MAX = 1000;'
run_mutant M22 H5

mutate "${CORE_MODELS}" '      } else if (capabilities.length > 0) notChat.add(id);' '      }'
run_mutant M23 H6

mutate "${CORE_MODELS}" '      if (!keyAccepted) keyRefused = true;' ''
run_mutant M24 K1

mutate "${CORE_MODELS}" 'if ((response.status === 401 || response.status === 403) && params.retryKey && !keyRefused) {' 'if (response.status === 401 && params.retryKey && !keyRefused) {'
run_mutant M25 A10

mutate "${CHECK}" '  if (snapshot.error) {
    deps.log("[mindstone] model capabilities at start: models.json can'"'"'t be read, so nothing was checked");
    return results;
  }
' ''
run_mutant M26 D6

mutate "${CHECK}" 'export const START_CHECK_PROVIDER_MS = 8_000;' 'export const START_CHECK_PROVIDER_MS = 5_000;'
run_mutant M27 H4

mutate "${CORE_MODELS}" '      if (keyAccepted) return sendKeyed(id);
' ''
run_mutant M28 K2

mutate "${CORE_MODELS}" '      if (!keyAccepted) keyRefused = true;' '      keyRefused = true;'
run_mutant M29 K3
if anchors_only; then anchors_finish ollama-cloud-vision "exactly once"; fi

[[ "${skipped}" == 0 ]] || echo "(${skipped} mutants not run: ONLY=${ONLY})"
echo "PASS: ${killed} of $((29 - skipped)) mutants run killed, each by its named assertion; every mutant built and parsed"
