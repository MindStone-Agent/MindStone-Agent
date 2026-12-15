#!/usr/bin/env bash
# Mutation check for smoke:local-provider-keys: each mutant below removes one layer of the local provider key
# rule, and the smoke must fail on it with the named check. A mutant that doesn't build or parse is an error
# here, never a kill. Run it alone: it rewrites source files and the built Pi base for a moment and puts every
# one back (checked by checksum) when it ends, however it ends.
#   L1 registration: any variable is accepted for a local provider
#   L2 the model listing reads and sends any variable for a local provider
#   L3 the request path (the gateway's policy in Pi's resolver) allows any variable for a local provider
#   L4 the provider Test (the gateway's check before a call, which a chat turn makes too) no longer refuses a
#       local provider's source with the rule
#   L5 the doctor no longer names a local provider's entry
#   L6 Pi's provider composer no longer names the provider when it resolves a models.json key
#   L7 Pi's auth storage no longer names the provider when it resolves a stored key
#   L8 a value no provider is named for is allowed
# MUTANT_ONLY="L1 L4" runs just those (exact ids; an id that matches no mutant is an error), and
# SKIP_UNMUTATED=1 skips the unmutated run, so the set can be split across several runs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-local-keys-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
GATEWAY_POLICY="packages/mindstone-gateway/src/provider-key-sources.ts"
CORE_PROBE="packages/mindstone-core/src/provider/local-models.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
PI_COMPOSER="vendor/pi/packages/coding-agent/dist/core/provider-composer.js"
PI_AUTH="vendor/pi/packages/coding-agent/dist/core/auth-storage.js"
FILES=("${GATEWAY_INDEX}" "${GATEWAY_POLICY}" "${CORE_PROBE}" "${DOCTOR}" "${PI_COMPOSER}" "${PI_AUTH}")

if [[ ! -f "${PI_COMPOSER}" ]]; then echo "build the Pi base first: npm run build:pi" >&2; exit 1; fi
for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced, so the built files are always the sources'.
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { { find packages/*/dist -name '*.js' -type f; echo "${PI_COMPOSER}"; echo "${PI_AUTH}"; } | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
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
trap cleanup EXIT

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

echo "== Local provider keys mutation check =="
build >/dev/null
CLEAN_BUILT="$(built_sum)"
if [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-local-provider-keys.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="L1 L2 L3 L4 L5 L6 L7 L8"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
run_mutant() {
  local id="$1" expected="$2"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  for file in "${PI_COMPOSER}" "${PI_AUTH}"; do node --check "${file}" || { echo "ERROR ${id}: ${file} does not parse" >&2; exit 1; }; done
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-local-provider-keys.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -Eq "${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected check /${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "${expected}" <<<"${out}" | cut -c1-200)"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}

mutate "${GATEWAY_INDEX}" "  if (body.env !== undefined && isLocalProviderId(providerId) && body.env !== localProviderKeyEnvName(providerId)) {" "  if (body.env !== undefined && isLocalProviderId(providerId) && providerId === \"no-such-provider\") {"
run_mutant L1 "registration: env 1 \(ANTHROPIC_API_KEY\) was not refused with 400"

mutate "${CORE_PROBE}" "    if (isLocalProviderId(params.providerId) && params.key.env !== localProviderKeyEnvName(params.providerId)) {" "    if (isLocalProviderId(params.providerId) && params.providerId === \"no-such-provider\") {"
run_mutant L2 "FAIL probe: ANTHROPIC_API_KEY: the listing sent Authorization"

mutate "${GATEWAY_POLICY}" "    if (isLocalKeySourceRefused(providerId, source)) return false;
" ""
run_mutant L3 'FAIL sink: local-openai \$ANTHROPIC_API_KEY: the resolver resolved it'

mutate "${GATEWAY_POLICY}" "  if (local) return localKeySourceMessage(refusedKeySourceDescription(local), local.providerId, local.source);
" ""
run_mutant L4 "ollama: Test: the refusal doesn't give the rule and the fix"

mutate "${DOCTOR}" "    for (const source of localKeySources) {" "    for (const source of localKeySources.slice(localKeySources.length)) {"
run_mutant L5 "local-openai: doctor: no line names the entry"

mutate "${PI_COMPOSER}" '`API key for provider "${providerId}"`, env, { providerId });' '`API key for provider "${providerId}"`, env);'
run_mutant L6 "allowed local-openai \(MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY\): Test failed"

mutate "${PI_AUTH}" "resolveConfigValue(credential.key, credential.env, { providerId: provider })" "resolveConfigValue(credential.key, credential.env)"
run_mutant L7 "allowed ollama \(MINDSTONE_LOCAL_OLLAMA_API_KEY\): Test failed"

mutate "${GATEWAY_POLICY}" "    if (providerId === undefined) return false;" "    if (providerId === undefined) return source.kind.length > 0;"
run_mutant L8 "a value no provider is named for is allowed"

[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== Local provider keys mutation check passed: ${killed} of ${TOTAL} mutants killed =="
