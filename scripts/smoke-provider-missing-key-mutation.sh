#!/usr/bin/env bash
# Mutation check for smoke:provider-missing-key: each mutant below breaks one part of how a turn on a provider
# with no usable key is answered, and the smoke must fail on it with the named check. A mutant that doesn't
# build is an error here, never a kill. Run it alone: it rewrites source files for a moment and puts every one
# back (checked by checksum) when it ends, however it ends.
#   K1 a whitespace-only value counts as a key
#   K2 a value in the stored credential's own env is not read
#   K3 a stored key with an unset variable is answered although Pi falls back to its own sources
#   K4 the stored auth.json key is not read (only models.json)
#   K5 the variables of a template are joined with "or"
#   K6 the session route's answer is a plain error again (the owner sees "MindStone routing failed")
#   K7 the session route trusts Pi's "configured" (a stored key resolving to spaces is sent)
#   K8 the session route passes "configured" for every provider
#   K9 the pi route has no missing-key check
#   K10 the pi route passes "configured" for every provider
#   K11 the pi route's other auth errors are plain errors again
#   K12 the session route's "first available" fallback may pick a provider whose stored key is blank
#   K13 registration takes a whitespace-only variable as set
#   K14 the pi route's key source refusal is a plain error again (the owner sees "MindStone routing failed")
#   K15 a key command that fails is said with the command's text
#   K16 a blank value from a stored key's own env is said as the gateway's variable to set
#   R4 the missing-key message carries the variables' values
#   R6 the pi route checks for a missing key before the key source refusal (it asks for the refused variable)
#   missing-key-message-not-registered-as-built: the route log cuts the missing-key message to a length
#   no-credentials-message-not-registered-as-built: the route log cuts the no-credentials message to a length
#   key-source-refusal-not-registered-as-built: the route log cuts a key source refusal to a length
#   route-log-carries-pi-words: the route log line carries Pi's words (masked), not their status, code and length
#   route-log-drops-failed-prefix: the route log line gives a refusal without the gateway's "the model call failed: " before it
#   route-log-keeps-text-around-refusal: the route log line keeps the provider's text around a refusal (the failure's whole message)
# MUTANT_ONLY="K1 K6" runs just those (exact ids; an id that matches no mutant is an error), and
# SKIP_UNMUTATED=1 skips the unmutated run, so the set can be split across several runs.
# MUTATION_ANCHORS_ONLY=1 builds nothing and runs no smoke: it checks that each mutant's text is still in its file exactly
# once, edits applied in order (scripts/lib/mutation-anchors.sh; npm run check:mutation-anchors runs every suite this way).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-missing-key-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_POLICY="packages/mindstone-gateway/src/provider-key-sources.ts"
PROVIDER="packages/mindstone-gateway/src/pi-provider.ts"
SESSION="packages/mindstone-gateway/src/pi-session-executor.ts"
GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
FILES=("${GATEWAY_POLICY}" "${PROVIDER}" "${SESSION}" "${GATEWAY_INDEX}")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced, so the built files are always the sources'.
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

echo "== Provider missing key mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-provider-missing-key.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ONLY=" ${MUTANT_ONLY:-} "
selected() { [[ -z "${MUTANT_ONLY:-}" || "${ONLY}" == *" $1 "* ]]; }
total=0
killed=0
ran=""
# $1 id, $2 the FAIL line expected (an extended regular expression); then pairs of file, old, new.
mutant() {
  local id="$1" expected="$2"
  shift 2
  total=$((total + 1))
  selected "${id}" || return 0
  ran="${ran} ${id}"
  while [[ $# -gt 0 ]]; do mutate "$1" "$2" "$3"; shift 3; done
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-provider-missing-key.sh 2>&1)" || status=$?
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
if anchors_only; then
  # Each mutant's edits go to a scratch copy in order; each anchor must be in its file exactly once.
  mutant() { local id="$1"; shift 2; while [[ $# -gt 0 ]]; do anchors_edit "$1" "$2" "$3"; shift 3; done; anchors_mutant "${id}"; }
fi

mutant K1 "FAIL pi-session stored whitespace: the provider endpoint got" \
  "${GATEWAY_POLICY}" 'names.filter((_name, index) => (values[index] ?? "").trim() === "")' 'names.filter((_name, index) => (values[index] ?? "") === "")'

mutant K2 "FAIL message rules: a variable the stored credential supplies is not named" \
  "${GATEWAY_POLICY}" '  if (typeof own === "string" && own !== "") return own;
' ''

mutant K3 "FAIL message rules: a stored key with an unset variable leaves Pi's fallback alone" \
  "${GATEWAY_POLICY}" 'if (configured && (unusable.length === 0 || values.includes(undefined))) return undefined;' 'if (configured && unusable.length === 0) return undefined;'

mutant K4 "FAIL message rules: a stored key Pi takes as configured but resolves to whitespace is named" \
  "${GATEWAY_POLICY}" '  if (stored !== undefined) {' '  if (stored !== undefined && stored === null) {'

mutant K5 "FAIL message rules: every variable of a template is named" \
  "${GATEWAY_POLICY}" '.join(", ")} and ${names[names.length - 1]}' '.join(", ")} or ${names[names.length - 1]}'

mutant K6 "FAIL pi-session unset: the answer is the generic routing failure" \
  "${SESSION}" '      if (missingKey) throw new PiSessionModelCallFailedError(missingKey);' '      if (missingKey) throw new Error(missingKey);'

mutant K7 "FAIL pi-session stored whitespace: the provider endpoint got" \
  "${SESSION}" '      const missingKey = providerMissingKeyMessage(this.#agentDir, explicit.provider, explicit.id, configured);' '      const missingKey = configured ? undefined : providerMissingKeyMessage(this.#agentDir, explicit.provider, explicit.id, configured);'

mutant K8 "FAIL pi-session unset: the answer doesn't say the provider has no API key" \
  "${SESSION}" '      const missingKey = providerMissingKeyMessage(this.#agentDir, explicit.provider, explicit.id, configured);' '      const missingKey = providerMissingKeyMessage(this.#agentDir, explicit.provider, explicit.id, true);'

mutant K9 "FAIL pi whitespace: the provider endpoint got" \
  "${PROVIDER}" '    if (missingKey) throw new PiSessionModelCallFailedError(missingKey);
' ''

mutant K10 "FAIL pi unset: the answer doesn't say the provider has no API key" \
  "${PROVIDER}" '    const missingKey = providerMissingKeyMessage(this.#agentDir, piModel.provider, piModel.id, configured);' '    const missingKey = providerMissingKeyMessage(this.#agentDir, piModel.provider, piModel.id, configured || true);'

mutant K11 "FAIL pi header variable: the answer is the generic routing failure" \
  "${PROVIDER}" '    if (!auth.ok) throw new PiSessionModelCallFailedError(withoutKeyCommandText(auth.error));' '    if (!auth.ok) throw new Error(auth.error);'

mutant K12 "FAIL pi-session fallback stored whitespace: the provider endpoint got" \
  "${SESSION}" ' && !providerMissingKeyMessage(this.#agentDir, model.provider, model.id, true));' ');'

mutant K13 "FAIL registration whitespace: registration logged no warning" \
  "${GATEWAY_INDEX}" 'if (parsed.env && !(process.env[parsed.env] ?? "").trim()) {' 'if (parsed.env && !(process.env[parsed.env] ?? "")) {'

mutant K14 "FAIL pi refused key variable: the answer is the generic routing failure" \
  "${PROVIDER}" '    if (refusal) throw new PiSessionModelCallFailedError(refusal);' '    if (refusal) throw new Error(refusal);'

mutant K15 "FAIL pi(-session)? command key: the answer carries COMMAND_TEXT" \
  "${GATEWAY_POLICY}" '  return error.replace(/( from shell command):[\s\S]*$/, "$1");' '  return error;'

mutant K16 "FAIL message rules: a blank value from the stored key's own env is said as the stored key's" \
  "${GATEWAY_POLICY}" '    const stored = unusable.filter((name) => credentialEnvGives(name, key?.credentialEnv));' '    const stored: string[] = [];'

mutant R4 "FAIL message rules: no message carries a seeded value" \
  "${GATEWAY_POLICY}" '  const model = `${providerId}/${modelId}`;' '  const model = `${providerId}/${modelId} ${values.join(" ")}`;'

mutant R6 "FAIL pi refused key variable: the refused variable was said as a missing API key" \
  "${PROVIDER}" '    const refusal = providerKeySourceRefusal(this.#agentDir, piModel.provider, piModel.id);
    if (refusal) throw new PiSessionModelCallFailedError(refusal);
' '' \
  "${PROVIDER}" '    if (missingKey) throw new PiSessionModelCallFailedError(missingKey);
' '    if (missingKey) throw new PiSessionModelCallFailedError(missingKey);
    const refusal = providerKeySourceRefusal(this.#agentDir, piModel.provider, piModel.id);
    if (refusal) throw new PiSessionModelCallFailedError(refusal);
'

mutant missing-key-message-not-registered-as-built "FAIL pi(-session)? unset: the route log line doesn't carry the refusal whole" \
  "${GATEWAY_POLICY}" '    return produced(`provider "${providerId}" has no API key because' '    return (`provider "${providerId}" has no API key because'

mutant no-credentials-message-not-registered-as-built "FAIL pi(-session)? no credentials: the route log line doesn't carry the refusal whole" \
  "${GATEWAY_POLICY}" '  return produced(`provider "${providerId}" has no credentials' '  return (`provider "${providerId}" has no credentials'

mutant key-source-refusal-not-registered-as-built "FAIL pi(-session)? refused key variable: the route log line doesn't carry the refusal whole" \
  "${GATEWAY_POLICY}" '  return produced(providerKeySourceRefusalText(agentDir, providerId, modelId));' '  return providerKeySourceRefusalText(agentDir, providerId, modelId);'

mutant route-log-carries-pi-words "FAIL pi(-session)? (header variable|command key): the route log line isn't Pi's error reduced to status, code and length" \
  "${GATEWAY_INDEX}" '(${provider.id}/${model.id}): ${logged}' '(${provider.id}/${model.id}): ${text}'

mutant route-log-drops-failed-prefix "FAIL pi(-session)? unset: the route log line doesn't carry the refusal whole" \
  "${GATEWAY_INDEX}" '`${PI_SESSION_MODEL_CALL_FAILED_PREFIX}${builtRefusal}`.slice(0, 1520)' 'builtRefusal.slice(0, 1520)'

mutant route-log-keeps-text-around-refusal "FAIL pi-session wrapped refusal: the route log line isn't the gateway's prefix and the refusal alone" \
  "${GATEWAY_INDEX}" '`${PI_SESSION_MODEL_CALL_FAILED_PREFIX}${builtRefusal}`.slice(0, 1520)' 'error.message.slice(0, 1520)'

if anchors_only; then anchors_finish provider-missing-key "exactly once"; fi
if [[ -n "${MUTANT_ONLY:-}" ]]; then
  for id in ${MUTANT_ONLY}; do [[ " ${ran} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
fi
count="$(wc -w <<<"${ran}" | tr -d ' ')"
echo "== Provider missing key mutation check passed: ${killed} of ${count} mutants killed (${total} defined) =="
