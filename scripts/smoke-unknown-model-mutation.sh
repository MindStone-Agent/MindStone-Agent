#!/usr/bin/env bash
# Mutation check for smoke:unknown-model (#638): each mutant below turns off or weakens one part of the refusal of a
# model the gateway doesn't have, and the smoke must fail on it with the named check (and route, where the mutant is
# in one route's provider). A mutant that doesn't apply exactly once or doesn't build is an error here, never a kill.
# Run it alone: it rewrites source files for a moment and puts every one back (checked by checksum) when it ends,
# however it ends. Binds the smoke's port (base+133), one mutant at a time.
#   M1  the refusal never refuses: the default model answers and the reply names the requested model (the issue)
#   M2  chat completions skips its own check (the turn's check answers instead, after storing the message)
#   M3  chat completions checks only a request that isn't streamed
#   M4  the Responses endpoint skips its own check
#   M5  the turn skips its check (/chat/send and App Engine runs)
#   M6  the refusal doesn't name the model
#   M7  the refusal answers 400, not 404
#   M8  an agent alias (mindstone/default) is checked as if it named a model (seen with no routing.defaultModel, where
#       the alias resolves to itself)
#   M9  the session route's provider says it knows every model
#   M10 the session route's provider says it knows no model
#   M11 the session route's provider wrapper doesn't offer the check (since #779 a provider with no model lookup knows
#       no id, so the configured model is refused too)
#   M12 the pi route's provider says it knows every model
#   M13 the pi route's provider says it knows no model
#   M14 chat completions' refusal has another error type
#   M15 the Responses refusal has another error type
#   M16 the Console (a role header sent) gets the 404, not the refusal as the assistant's reply
#   M17 the Console's backstop (a registry that changed between the two lookups) doesn't answer as a reply
#   M18 the backstop stores the refusal as a reply, not an event
#   M19 the backstop's refused turn counts as asked: identity formation isn't given back and the path is moved on
#   (M17-M19 are killed by K5, which calls the backstop directly: no request in this smoke reaches it since #779)
#   MC1 the Console's exemption put back (#779): its request goes on to the route and is stored as a refusal
#   M20 the owner-and-not-an-alias guard is gone: with no routing.defaultModel the alias is refused for everyone
#   M21 the session route's lookup ignores letter case
#   M22 the pi route's lookup ignores letter case
# MUTANT_ONLY="M1 M4" runs just those (exact ids), and SKIP_UNMUTATED=1 skips the unmutated run.
# MUTATION_ANCHORS_ONLY=1 builds nothing and runs no smoke: it checks that every anchor is still in its file exactly once
# (scripts/lib/mutation-anchors.sh; npm run check:mutation-anchors runs it for every suite).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-unknown-model-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
EXECUTOR="packages/mindstone-gateway/src/pi-session-executor.ts"
SESSION_PROVIDER="packages/mindstone-gateway/src/pi-session-provider.ts"
PI_PROVIDER="packages/mindstone-gateway/src/pi-provider.ts"
TURN_ID_RULE="packages/mindstone-gateway/src/turn-id-rule.ts"
FILES=("${GATEWAY_INDEX}" "${EXECUTOR}" "${SESSION_PROVIDER}" "${PI_PROVIDER}" "${TURN_ID_RULE}")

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

echo "== Unknown model mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  out="$(SMOKE_SKIP_BUILD=1 ./scripts/smoke-unknown-model.sh 2>&1)" || { echo "the smoke fails without a mutant:" >&2; grep -E '^FAIL' <<<"${out}" >&2; exit 1; }
  grep -q '^Unknown model smoke test passed' <<<"${out}" || { echo "the smoke did not report a pass" >&2; exit 1; }
fi

ALL_IDS="M1 M2 M3 M4 M5 M6 M7 M8 M9 M10 M11 M12 M13 M14 M15 M16 M17 M18 M19 MC1 M20 M21 M22"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
# $2: the check the smoke must fail on, as a pattern for its FAIL line ("U1\[pi-session\]", or "U1\[" for any route).
run_mutant() {
  local id="$1" expected="$2"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SMOKE_SKIP_BUILD=1 ./scripts/smoke-unknown-model.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -Eq "^FAIL ${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected check /${expected}/" >&2
    grep -E '^FAIL' <<<"${out}" | cut -c1-200 | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "^FAIL ${expected}" <<<"${out}" | cut -c1-200)"
  killed=$((killed + 1))
  restore
}
if anchors_only; then
  # The edits go to a scratch copy; each mutant's anchor must be in its file exactly once, as the real mutate wants.
  mutate() { anchors_edit "$1" "$2" "$3"; }
  run_mutant() { anchors_mutant "$1"; }
fi

selected M1 && mutate "${TURN_ID_RULE}" '  if (known) return undefined;' '  if (known || !known) return undefined;'
run_mutant M1 'U1\['
selected M2 && mutate "${GATEWAY_INDEX}" '    if (chatUnknownModel) {' '    if (chatUnknownModel && Math.random() < 0) {'
run_mutant M2 'U1\['
selected M3 && mutate "${GATEWAY_INDEX}" '    if (chatUnknownModel) {' '    if (chatUnknownModel && input.stream !== true) {'
run_mutant M3 'U2\['
selected M4 && mutate "${GATEWAY_INDEX}" '    if (responsesUnknownModel) {' '    if (responsesUnknownModel && Math.random() < 0) {'
run_mutant M4 'U3\['
selected M5 && mutate "${GATEWAY_INDEX}" '  if (unknownModel) return {' '  if (unknownModel && Math.random() < 0) return {'
run_mutant M5 'U5\['
selected M6 && mutate "${TURN_ID_RULE}" 'return `The model ${shown} isn'"'"'t available' 'return `The model isn'"'"'t available'
run_mutant M6 'U1\['
selected M7 && mutate "${TURN_ID_RULE}" 'const UNKNOWN_MODEL_STATUS = 404;' 'const UNKNOWN_MODEL_STATUS = 400;'
run_mutant M7 'U1\['
selected M8 && mutate "${TURN_ID_RULE}" '  if (input.audience !== "owner" || isAgentModelAlias(requested, input.config)) return undefined;' '  if (input.audience !== "owner") return undefined;'
run_mutant M8 'C7\['
selected M9 && mutate "${EXECUTOR}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) || true;'
run_mutant M9 'U1\[pi-session\]'
selected M10 && mutate "${EXECUTOR}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) && false;'
run_mutant M10 'C1\[pi-session\]'
selected M11 && mutate "${SESSION_PROVIDER}" '  knowsModel(modelId: string): Promise<boolean> {' '  knowsModelRemoved(modelId: string): Promise<boolean> {'
run_mutant M11 'C1\[pi-session\]'
selected M12 && mutate "${PI_PROVIDER}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) || true;'
run_mutant M12 'U1\[pi\]'
selected M13 && mutate "${PI_PROVIDER}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) && false;'
run_mutant M13 'C1\[pi\]'
selected M14 && mutate "${GATEWAY_INDEX}" 'openAiError(chatUnknownModel, "invalid_request_error", UNKNOWN_MODEL_CODE)' 'openAiError(chatUnknownModel, "not_found_error", UNKNOWN_MODEL_CODE)'
run_mutant M14 'U1\['
selected M15 && mutate "${GATEWAY_INDEX}" 'openAiError(responsesUnknownModel, "invalid_request_error", UNKNOWN_MODEL_CODE)' 'openAiError(responsesUnknownModel, "not_found_error", UNKNOWN_MODEL_CODE)'
run_mutant M15 'U3\['
selected M16 && mutate "${GATEWAY_INDEX}" $'      if (roleHeaderSent) {\n        const unknownNoticeId' $'      if (Math.random() < 0) {\n        const unknownNoticeId'
run_mutant M16 'K1\['
selected M17 && mutate "${GATEWAY_INDEX}" '  if (!(routed.routed && roleHeaderSent && unknownModelRefused(routed.body))) return routed;' '  if (!(routed.routed && roleHeaderSent && unknownModelRefused(routed.body)) || Math.random() >= 0) return routed;'
run_mutant M17 'K5\['
selected M18 && mutate "${GATEWAY_INDEX}" $'    role: "event",\n    text: typeof refusalText' $'    role: "assistant",\n    text: typeof refusalText'
run_mutant M18 'K5\['
selected M19 && mutate "${GATEWAY_INDEX}" '  return classificationRefused(body) || setupIncompleteAnswered(body) || unknownModelAnswered(body);' '  return classificationRefused(body) || setupIncompleteAnswered(body);'
run_mutant M19 'K5\['
selected MC1 && mutate "${GATEWAY_INDEX}" $'    if (chatUnknownModel) {\n      if (roleHeaderSent) {' $'    if (chatUnknownModel && !roleHeaderSent) {\n      if (roleHeaderSent) {'
run_mutant MC1 'K3\['
selected M20 && mutate "${TURN_ID_RULE}" $'  if (input.audience !== "owner" || isAgentModelAlias(requested, input.config)) return undefined;\n' ''
run_mutant M20 'C7\['
selected M21 && mutate "${EXECUTOR}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) || Boolean(await this.#explicitPiModel(modelId.toLowerCase()));'
run_mutant M21 'U1\[pi-session\]'
selected M22 && mutate "${PI_PROVIDER}" '    return Boolean(await this.#explicitPiModel(modelId));' '    return Boolean(await this.#explicitPiModel(modelId)) || Boolean(await this.#explicitPiModel(modelId.toLowerCase()));'
run_mutant M22 'U1\[pi\]'

if anchors_only; then anchors_finish unknown-model "exactly once"; fi
echo "Unknown model mutation check passed: ${killed} of ${TOTAL} mutants killed."
