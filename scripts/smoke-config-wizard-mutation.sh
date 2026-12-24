#!/usr/bin/env bash
# Mutation check for smoke:config-wizard: each mutant breaks how one setup step stores or sends a
# pasted secret (or escapes an environment-variable reference), or how the doctor's auth summary
# reads a stored value, and the smoke must fail on it with the named assertion. A mutant that
# doesn't build is an error here, never a kill. Run it alone: it rewrites source files for a
# moment and puts every one back (checked by checksum) when it ends, however it ends.
#   M1  local model provider stores a pasted key unescaped
#   M2  Ollama Cloud stores a pasted key unescaped
#   M3  provider auth stores a pasted key unescaped in auth.json
#   M4  Ollama Cloud escapes its environment-variable reference
#   M5  provider auth escapes its environment-variable reference
#   M6  the stored-key auth summary reads an escaped literal as an environment reference
#   M7  the local model step's live model listing sends the escaped key, not the key as typed
#   M8  the auth summary's parser names environment variables in a "!command" value
#   M9  the auth summary labels a "!command" value a stored key
#   M10 Ollama Cloud escapes a pasted key only when it contains "!"
#   M11 Ollama Cloud's variable prompt suggests OLLAMA_API_KEY
#   M12 Ollama Cloud's variable prompt falls back to OLLAMA_API_KEY when left empty
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-config-wizard-mutation.XXXXXX")"

WIZARD="packages/mindstone-core/src/wizard/config.ts"
LOCAL_MODELS="packages/mindstone-core/src/provider/local-models.ts"
PROVIDER_AUTH="packages/mindstone-cli/src/provider-auth.ts"
FILES=("${WIZARD}" "${LOCAL_MODELS}" "${PROVIDER_AUTH}")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced: a restored file keeps no older timestamp an incremental build could skip.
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

echo "== config wizard pasted secret mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
anchors_only || echo "-- unmutated: the smoke passes"
anchors_only || SKIP_BUILD=1 ./scripts/smoke-config-wizard.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
run_mutant() {
  local id="$1" expected="$2"
  # The mutant must build (TypeScript type-checks and emits): a broken file is not a kill.
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  # The mutant reached the built files the smoke runs, and only it: the previous mutant is gone.
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-config-wizard.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -Eq "^FAIL ${expected}:" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected assertion ${expected}" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id} by ${expected} (all failures: $(grep -E "^FAIL" <<<"${out}" | cut -d: -f1 | sed 's/^FAIL //' | tr '\n' ' '))"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}
if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

mutate "${WIZARD}" '    apiKey: apiKey === undefined ? undefined : literalConfigValue(apiKey),
    probeApiKey: apiKey,' '    apiKey: apiKey,
    probeApiKey: apiKey,'
run_mutant M1 "wizard\.local\.pastedKeyLiteral"

mutate "${WIZARD}" '    if (!probeApiKey) return undefined;
    apiKey = literalConfigValue(probeApiKey);' '    if (!probeApiKey) return undefined;
    apiKey = probeApiKey;'
run_mutant M2 "wizard\.ollamaCloud\.pastedKeyLiteral"

mutate "${PROVIDER_AUTH}" '    : { type: "api_key", key: literalConfigValue(request.apiKey) };' '    : { type: "api_key", key: request.apiKey };'
run_mutant M3 "wizard\.auth\.pastedKeyLiteral"

mutate "${WIZARD}" '    apiKey = `$${envVar}`;' '    apiKey = literalConfigValue(`$${envVar}`);'
run_mutant M4 "wizard\.ollamaCloud\.envReferenceUnchanged"

mutate "${PROVIDER_AUTH}" '    ? { type: "api_key", key: `$${request.envVar}` }' '    ? { type: "api_key", key: literalConfigValue(`$${request.envVar}`) }'
run_mutant M5 "wizard\.auth\.envReferenceUnchanged"

mutate "${LOCAL_MODELS}" '  const envVars = configValueEnvNames(apiKey);
  if (envVars.length) return `env: ${envVars.join(", ")}`;' '  const envVars = apiKey.match(/\$\{?[A-Za-z_][A-Za-z0-9_]*\}?/g)?.map((entry) => entry.replace(/[${}]/g, ""));
  if (envVars?.length) return `env: ${envVars.join(", ")}`;'
run_mutant M6 "wizard\.local\.authSummaryLiteral"

mutate "${WIZARD}" '    probeApiKey: apiKey,' '    probeApiKey: apiKey === undefined ? undefined : literalConfigValue(apiKey),'
run_mutant M7 "wizard\.local\.probeKeyAsTyped"

mutate "${LOCAL_MODELS}" 'export function configValueEnvNames(value: string): string[] {
  if (value.startsWith("!")) return [];
' 'export function configValueEnvNames(value: string): string[] {
'
run_mutant M8 "wizard\.authSummary\.parsesAsPi"

mutate "${LOCAL_MODELS}" '  if (apiKey.startsWith("!")) return "command (refused as a key source unless the host allows it)";
' ''
run_mutant M9 "wizard\.authSummary\.commandLabel"

mutate "${WIZARD}" '    apiKey = literalConfigValue(probeApiKey);' '    apiKey = probeApiKey.includes("!") ? literalConfigValue(probeApiKey) : probeApiKey;'
run_mutant M10 "wizard\.ollamaCloud\.pastedKeyLiteral"

mutate "${WIZARD}" '      initialValue: "MINDSTONE_OLLAMA_CLOUD_API_KEY",' '      initialValue: "OLLAMA_API_KEY",'
run_mutant M11 "wizard\.ollamaCloud\.defaultVariable"

mutate "${WIZARD}" '    })) ?? "MINDSTONE_OLLAMA_CLOUD_API_KEY";' '    })) ?? "OLLAMA_API_KEY";'
run_mutant M12 "wizard\.ollamaCloud\.defaultVariable"

if anchors_only; then anchors_finish config-wizard "exactly once"; fi
echo "all ${killed} mutants killed"
