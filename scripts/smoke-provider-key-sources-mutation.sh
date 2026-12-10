#!/usr/bin/env bash
# Mutation check for smoke:provider-key-sources (GHSA-95v5-rhf2-g45c): each mutant below breaks one
# part of the refusal, and the smoke must fail on it with the named assertion. A mutant that doesn't
# build or parse is an error here, never a kill. Run it alone: it rewrites source files and the built
# Pi base for a moment and puts every one back (checked by checksum) when it ends, however it ends.
#   M1 the gateway's policy allows everything (the guard removed)
#   M2 the flag check inverted
#   M3 the doctor skips the isolated directory (PI_CODING_AGENT_DIR)
#   M4 the policy is not installed by the provider loader (lists, doctor, provider Test)
#   M5 the policy is not installed by the session loader (chat turns)
#   M6 the policy no longer refuses a gateway credential variable by name (the turn check still does;
#      the provider is then offered as available)
#   M7 the policy no longer refuses a gateway credential copied under another name (likewise)
#   M8 Pi's resolver ignores the policy (the vendor patch's guard removed)
#   M9 Pi offers a refused provider as available (the vendor patch's availability check removed)
#   M10 the flag is read live from the process environment, not once at start
#   M11 Pi reports a refused key as configured (the vendor patch's auth status check removed)
#   M12 Pi's resolver stops raising the refusal and falls through to its own error (which quotes the value)
#   M13 the gateway's doctor no longer compares values with the gateway's credentials
#   M14 the provider Test no longer says a refused provider is refused (Pi alone says it isn't configured)
#   M15 a copy of the admin token is no longer recognized (the digest compare removed)
#   M16 a copy of the gateway token file's contents is no longer recognized
#   M17 the default gateway credential variable names are no longer refused
#   M18 a value is no longer compared word by word ("Bearer <token>")
#   M19 a chat turn on a refused provider no longer says why (the session's refusal check removed)
#   M20 Pi offers a refused provider as available when a stored key would serve it
#   M21 a model's own refused header refuses only that model, not its provider
#   M22 the scan reads a header's variable from the process only, not from the provider's stored credential
#   M23 the admin API's env registration compares a variable's value only whole, not word by word
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-key-sources-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_POLICY="packages/mindstone-gateway/src/provider-key-sources.ts"
CORE_FLAG="packages/mindstone-core/src/provider/key-sources.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
PROVIDER_LOADER="packages/mindstone-gateway/src/pi-provider.ts"
SESSION_LOADER="packages/mindstone-gateway/src/pi-session-executor.ts"
PI_RESOLVER="vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"
PI_COMPOSER="vendor/pi/packages/coding-agent/dist/core/provider-composer.js"
GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
GATEWAY_CREDENTIALS="packages/mindstone-gateway/src/gateway-credentials.ts"
FILES=("${GATEWAY_POLICY}" "${CORE_FLAG}" "${DOCTOR}" "${PROVIDER_LOADER}" "${SESSION_LOADER}" "${GATEWAY_INDEX}" "${GATEWAY_CREDENTIALS}" "${PI_RESOLVER}" "${PI_COMPOSER}")

if [[ ! -f "${PI_RESOLVER}" ]]; then echo "build the Pi base first: npm run build:pi" >&2; exit 1; fi
for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced: a restored file keeps no older timestamp an incremental build could skip, so the
# built files are always the sources' (a skipped rebuild once left a mutant in the next one's build).
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
# The built JavaScript the smoke runs: the packages' and the two patched Pi files.
built_sum() { { find packages/*/dist -name '*.js' -type f; echo "${PI_RESOLVER}"; echo "${PI_COMPOSER}"; } | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  # A plain copy: the file gets a new timestamp.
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

echo "== Provider key sources mutation check =="
build >/dev/null
CLEAN_BUILT="$(built_sum)"
echo "-- unmutated: the smoke passes"
./scripts/smoke-provider-key-sources.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
run_mutant() {
  local id="$1" expected="$2"
  # The mutant must build (TypeScript) or parse (the built Pi base): a broken file is not a kill.
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  for file in "${PI_RESOLVER}" "${PI_COMPOSER}"; do node --check "${file}" || { echo "ERROR ${id}: ${file} does not parse" >&2; exit 1; }; done
  # The mutant reached the built files the smoke runs, and only it: the previous mutant is gone.
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-provider-key-sources.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -Eq "${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected assertion /${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "${expected}" <<<"${out}" | cut -c1-200)"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}

mutate "${GATEWAY_POLICY}" "if (providerKeySourcesAllowed()) return true;" "if (providerKeySourcesAllowed() || source.kind.length > 0) return true;"
run_mutant M1 "markers after the turns"

mutate "${CORE_FLAG}" 'process.env[PROVIDER_KEY_SOURCES_ENV] === "1"' 'process.env[PROVIDER_KEY_SOURCES_ENV] !== "1"'
run_mutant M2 "the doctor says the flag is on"

mutate "${DOCTOR}" "const keySourceDirs = [paths.piAgentDir, ..." "const keySourceDirs = [..."
run_mutant M3 'the doctor has no refusal for p-key \(API key\) in the isolated directory'

mutate "${PROVIDER_LOADER}" "  await installProviderKeySourcePolicy(projectRoot);
  const [{ ModelRuntime }" "  const [{ ModelRuntime }"
run_mutant M4 "markers after the model lists and the doctor alone, before any turn"

mutate "${SESSION_LOADER}" "  await installProviderKeySourcePolicy(projectRoot);
  const [sdk" "  const [sdk"
run_mutant M5 "markers after turns on a fresh gateway, before any list"

mutate "${GATEWAY_POLICY}" "    if (gatewayCredentialEnvNames(config).includes(source.name)) return false;
" ""
run_mutant M6 "p-env-password is offered as available"

mutate "${GATEWAY_POLICY}" 'return !credentialCandidates(source.value ?? "").some((part) => holdsGatewayCredential(part, config, configPath));' "return true;"
run_mutant M7 "p-env-copy is offered as available"

mutate "${PI_RESOLVER}" "const policy = configValuePolicy;" "const policy = undefined;"
run_mutant M8 "markers after the turns"

mutate "${PI_COMPOSER}" "if (!checked.every((value) => isConfigValueAllowed(value, checkedEnv)))" "if (false)"
run_mutant M9 "p-key is offered as available"

mutate "${CORE_FLAG}" "  return ALLOWED_AT_START;" '  return process.env[PROVIDER_KEY_SOURCES_ENV] === "1";'
run_mutant M10 "a later process environment change turned the flag on"

mutate "${PI_COMPOSER}" "    if (!isConfigValueAllowed(value))
        return { configured: false };
" ""
run_mutant M11 "p-key is reported as configured"

mutate "${PI_RESOLVER}" "    if (refused && configValuePolicy)
        throw new ConfigValueRefusedError(configValuePolicy.refusal(description, refused));
" ""
run_mutant M12 "the resolver's refusal is not its own error"

mutate "${GATEWAY_INDEX}" ", holdsGatewayCredential: holdsCredential });" " });"
run_mutant M13 'the doctor has no refusal for p-env-copy'

mutate "${PROVIDER_LOADER}" "    const refusal = providerKeySourceRefusal(this.#agentDir, provider, modelId);
    if (refusal) return { ok: false, model: id, error: refusal };
" ""
run_mutant M14 "the p-auth Test doesn't say why it is refused"

mutate "${GATEWAY_CREDENTIALS}" 'return Boolean(adminDigest && createHash("sha256").update(candidate).digest().equals(adminDigest));' "return false;"
run_mutant M15 "the stub received the admin token"

mutate "${GATEWAY_CREDENTIALS}" "return held.length > 0 && held === value;" "return false;"
run_mutant M16 "the stub received the token file's contents"

mutate "${CORE_FLAG}" "...DEFAULT_GATEWAY_CREDENTIAL_ENV]" "]"
run_mutant M17 "the stub received the default token variable's value"

mutate "${CORE_FLAG}" "return [...new Set([whole, ...whole.split(/\\s+/).filter((part) => part.length >= 8)])];" "return [whole];"
run_mutant M18 "the stub received the service token"

mutate "${SESSION_LOADER}" "      const refusal = providerKeySourceRefusal(this.#agentDir, explicit.provider, explicit.id);
      if (refusal) throw new PiSessionModelCallFailedError(refusal);
" ""
run_mutant M19 "p-shadow: the turn's error doesn't say why"

mutate "${PI_COMPOSER}" "const checked = [...(rawKey === undefined ? [] : [rawKey])," "const checked = [...(input.credential || rawKey === undefined ? [] : [rawKey]),"
run_mutant M20 "p-shadow is offered as available"

mutate "${GATEWAY_POLICY}" "  const refused = refusedSources(agentDir, providerId)[0];" "  const refused = refusedSources(agentDir, providerId).find((source) => source.modelId === undefined || source.modelId === _modelId);"
run_mutant M21 "p-model-header/m2: the turn was answered"

mutate "${CORE_FLAG}" "    if (env) for (const field of fields.slice(start)) field.env = env;
" ""
run_mutant M22 "the doctor has no refusal for p-env-stored"

mutate "${GATEWAY_INDEX}" "credentialCandidates(envValue).some((part) => holdsGatewayCredential(part, loaded.config, configPath))" "holdsGatewayCredential(envValue.trim(), loaded.config, configPath)"
run_mutant M23 "the SMOKE_BEARER_API_KEY registration was not refused"

echo "== Provider key sources mutation check passed: ${killed} of 23 mutants killed =="
