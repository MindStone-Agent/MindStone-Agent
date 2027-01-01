#!/usr/bin/env bash
# Mutation check for smoke:provider-key-sources (GHSA-95v5-rhf2-g45c): each mutant below breaks one
# part of the refusal, and the smoke must fail on it with the named assertion. A mutant that doesn't
# build or parse is an error here, never a kill. Run it alone: it rewrites source files and the built
# Pi base for a moment and puts every one back (checked by checksum) when it ends, however it ends.
#   M1 the gateway's policy allows everything
#   M2 the flag check inverted
#   M3 the doctor skips the isolated directory (PI_CODING_AGENT_DIR)
#   M4 the provider loader doesn't install the policy
#   M5 the session loader doesn't install the policy
#   M6, M7, M13, M15-M18, M22-M25 one part of the gateway credential rule removed (policy, doctor, registration)
#   M8, M9, M11, M12, M20 one hunk of the vendor patch removed
#   M10 the flag is read live from the process environment, not once at start
#   M14 the provider Test no longer names a refused provider's field
#   M19 a chat turn on a refused provider no longer names the field
#   M21 a model's own refused header refuses only that model, not its provider
#   M26 the CLI sign-in runtime doesn't install the policy
#   M27 a Pi base without the hook isn't reported for the gateway's start
#   M28 doctor line ids can repeat
#   M29 the gateway doesn't log a Pi base without the hook at start
#   M30-M33 one part of the contained-credential check removed (the admin token from its variable, the
#       base64url form, the other alignments, values with line breaks)
#   M34, M35 a connector's token variable, or file, checked only for a whole gateway credential again
#   M36 a stored secret (provider, MCP server or web search key) checked only for a whole gateway credential again
#   M37 gateway-credentials.ts keeps its own copy of the credential file rule again
#   M38, M39 the API key route, or local provider registration, reads a stored secret itself again and
#       checks it only for a whole gateway credential
#   M40 the doctor no longer reports stored literal keys holding the gateway credential
#   M41 the doctor no longer reports an MCP server's stored token holding it
#   M42 readProviderSecret matches the gateway's credential files without following a link to a missing one
#   M43 the doctor fails as a whole when the MCP server list can't be read
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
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
CLI_LOGIN="packages/mindstone-cli/src/pi-login.ts"
FILES=("${GATEWAY_POLICY}" "${CORE_FLAG}" "${DOCTOR}" "${PROVIDER_LOADER}" "${SESSION_LOADER}" "${GATEWAY_INDEX}" "${GATEWAY_CREDENTIALS}" "${CLI_LOGIN}" "${PI_RESOLVER}" "${PI_COMPOSER}")

if anchors_only; then anchors_need_built provider-key-sources "${PI_RESOLVER}" "${PI_COMPOSER}"; fi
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

echo "== Provider key sources mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
anchors_only || echo "-- unmutated: the smoke passes"
anchors_only || ./scripts/smoke-provider-key-sources.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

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
if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

mutate "${GATEWAY_POLICY}" "if (providerKeySourcesAllowed()) return true;" "if (providerKeySourcesAllowed() || source.kind.length > 0) return true;"
# The provider list counts a provider refused for its key sources as unavailable whatever the resolver says
# (refusedKeySourceProviders), so this mutant is caught where the policy is the only guard: the resolver itself.
run_mutant M1 "sink: a command for p-key resolved"

mutate "${CORE_FLAG}" 'process.env[PROVIDER_KEY_SOURCES_ENV] === "1"' 'process.env[PROVIDER_KEY_SOURCES_ENV] !== "1"'
run_mutant M2 "the doctor says the flag is on"

mutate "${DOCTOR}" "const keySourceDirs = [paths.piAgentDir, ..." "const keySourceDirs = [..."
run_mutant M3 'the doctor has no refusal for p-key \(API key\) in the isolated directory'

mutate "${PROVIDER_LOADER}" "  await installProviderKeySourcePolicy(projectRoot);
  const [{ ModelRuntime }" "  const [{ ModelRuntime }"
run_mutant M4 "provider loader: it doesn't install the provider key source policy"

mutate "${SESSION_LOADER}" "  await installProviderKeySourcePolicy(projectRoot);
  const [sdk" "  const [sdk"
run_mutant M5 "session loader: it doesn't install the provider key source policy"

mutate "${GATEWAY_POLICY}" "    if (gatewayCredentialEnvNames(config).includes(source.name)) return false;
" ""
# The provider list also counts a provider refused for its key sources as unavailable (refusedKeySourceProviders), so
# this mutant is caught where the policy is the only guard: the resolver, given the variable's name alone.
run_mutant M6 "sink: p-cred-3's gateway credential variable resolved"

mutate "${GATEWAY_POLICY}" 'return !(source.value !== undefined && source.value.trim() !== "" && carriesGatewayCredential(source.value, config, configPath));' "return true;"
run_mutant M7 "p-cred-2 is offered as available"

mutate "${PI_RESOLVER}" "const policy = configValuePolicy;" "const policy = undefined;"
run_mutant M8 "p-key is offered as available"

mutate "${PI_COMPOSER}" "if (!checked.every((value) => isConfigValueAllowed(value, checkedEnv, { providerId })))" "if (false)"
run_mutant M9 "p-key is offered as available"

mutate "${CORE_FLAG}" "  return ALLOWED_AT_START;" '  return process.env[PROVIDER_KEY_SOURCES_ENV] === "1";'
run_mutant M10 "a later process environment change turned the flag on"

mutate "${PI_COMPOSER}" "    if (!isConfigValueAllowed(value, undefined, providerId === undefined ? undefined : { providerId }))
        return { configured: false };
" ""
run_mutant M11 "p-key is reported as configured"

mutate "${PI_RESOLVER}" "    if (refused && configValuePolicy)
        throw new ConfigValueRefusedError(configValuePolicy.refusal(description, refused, context));
" ""
run_mutant M12 "the resolver's refusal is not its own error"

mutate "${GATEWAY_INDEX}" ", holdsGatewayCredential: holdsCredential, mcpStoredSecretRefusals, ...(sandboxProjectResult" ", mcpStoredSecretRefusals, ...(sandboxProjectResult"
run_mutant M13 'the doctor has no refusal for p-cred-2'

mutate "${PROVIDER_LOADER}" "    const refusal = providerKeySourceRefusal(this.#agentDir, provider, modelId);
    if (refusal) return { ok: false, model: id, error: refusal };
" ""
run_mutant M14 "the p-auth Test doesn't say why it is refused"

mutate "${GATEWAY_CREDENTIALS}" 'return Boolean(adminDigest && createHash("sha256").update(candidate).digest().equals(adminDigest));' "return false;"
run_mutant M15 "an admin token known only by its digest isn't recognized"

mutate "${GATEWAY_CREDENTIALS}" "return held.length > 0 && held === value;" "return false;"
run_mutant M16 "a refused value reached the provider \(SMOKE_FILE_TOKEN\)"

mutate "${CORE_FLAG}" "...DEFAULT_GATEWAY_CREDENTIAL_ENV]" "]"
run_mutant M17 "a refused value reached the provider \(MINDSTONE_AGENT_GATEWAY_TOKEN\)"

mutate "${CORE_FLAG}" "return [...new Set([whole, ...whole.split(/\\s+/).filter((part) => part.length >= 8)])];" "return [whole];"
run_mutant M18 "a refused value reached the provider \(SMOKE_FILE_TOKEN\)"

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
run_mutant M22 "the doctor has no refusal for p-cred-9"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" "carriesGatewayCredential(envValue, loaded.config, configPath)" "holdsGatewayCredential(envValue.trim(), loaded.config, configPath)"
run_mutant M23 "the MINDSTONE_LOCAL_LMSTUDIO_API_KEY registration was not refused"

mutate "${GATEWAY_CREDENTIALS}" "value.includes(credential) || base64Forms(credential)" "base64Forms(credential)"
run_mutant M24 "p-cred-10 is offered as available"

mutate "${GATEWAY_CREDENTIALS}" " || base64Forms(credential).some((form) => compact.includes(form))" ""
run_mutant M25 "p-cred-11 is offered as available"

mutate "${CLI_LOGIN}" "  await installProviderKeySourcePolicy(projectRoot);
" ""
run_mutant M26 "CLI sign-in: it doesn't install the provider key source policy"

mutate "${GATEWAY_POLICY}" '    return hookProblem(resolver);' "    return undefined;"
run_mutant M27 "a Pi base without the hook isn't reported"

mutate "${DOCTOR}" '      for (let count = 2; usedIds.has(id); count += 1) id = `provider.keySource.${shownId} (${count})`;
' ""
run_mutant M28 "the doctor repeats a line id"

mutate "${GATEWAY_INDEX}" '      if (problem) console.error(`[mindstone] ${problem}`);' "      void problem;"
run_mutant M29 "the gateway didn't log the missing hook at start"

mutate "${GATEWAY_CREDENTIALS}" "    const held = process.env[adminEnv.trim()]?.trim();
    if (held) values.push(held);" "    const held = process.env[adminEnv.trim()]?.trim();"
run_mutant M30 "p-cred-14 is offered as available"

mutate "${GATEWAY_CREDENTIALS}" 'if (core.length >= 16) forms.push(core, core.replace(/\+/g, "-").replace(/\//g, "_"));' "if (core.length >= 16) forms.push(core);"
run_mutant M31 "p-cred-15 is offered as available"

mutate "${GATEWAY_CREDENTIALS}" "for (let shift = 0; shift < 3; shift += 1) {" "for (let shift = 0; shift < 1; shift += 1) {"
run_mutant M32 "p-cred-13 is offered as available"

mutate "${GATEWAY_CREDENTIALS}" "  const compact = value.replace(/\s+/g, \"\");" "  const compact = value;"
run_mutant M33 "a value with line breaks isn't recognized"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '      const held = process.env[value]?.trim();
      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";' '      const held = process.env[value]?.trim();
      if (held && holdsGatewayCredential(held, config, configPath)) return "a gateway credential";'
run_mutant M34 "the connector's token variable holding a gateway credential was not refused"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '        // Missing: the connector reports it as unresolved.
      }
      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";' '        // Missing: the connector reports it as unresolved.
      }
      if (held && holdsGatewayCredential(held, config, configPath)) return "a gateway credential";'
run_mutant M35 "the connector's token file holding a gateway credential was not refused"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '  if (carriesGatewayCredential(value, config, configPath)) {
    return { status: 422, error: "that is a gateway credential and can'"'"'t be used as a provider key", reason: "host_only" };
  }
  // The stored secret ownership rule, after the guards above (their refusals answer first): only its owner uses it.' '  if (holdsGatewayCredential(value, config, configPath)) {
    return { status: 422, error: "that is a gateway credential and can'"'"'t be used as a provider key", reason: "host_only" };
  }
  // The stored secret ownership rule, after the guards above (their refusals answer first): only its owner uses it.'
run_mutant M36 "the web search key holding a gateway credential was not refused"

mutate "${GATEWAY_CREDENTIALS}" 'import { readFileSync } from "node:fs";' 'import { readFileSync } from "node:fs";
import { dirname, isAbsolute, resolve as resolvePath } from "node:path";'
mutate "${GATEWAY_CREDENTIALS}" '  return gatewayCredentialFiles(config, configPath);' '  void gatewayCredentialFiles;
  const gateway = config?.gateway as { auth?: { tokenFile?: unknown }; admin?: { tokenFile?: unknown } } | undefined;
  return [gateway?.auth?.tokenFile, gateway?.admin?.tokenFile]
    .filter((file): file is string => typeof file === "string" && file.trim() !== "")
    .map((file) => (isAbsolute(file) ? resolvePath(file) : resolvePath(dirname(configPath), file)));'
run_mutant M37 "hostCredentialFiles no longer returns core's gatewayCredentialFiles"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '      const read = readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: providerId }, { address: providerSendAddress(agentDir, providerId), requireBound: false });
      if ("error" in read) {
        refuse(read.status, { error: read.error }, { reason: read.reason, provider: providerId });
        return;
      }
      const value = read.value;' '      const secretPath = resolvePath(`${paths.dataDir}/secrets`, secret);
      let value = "";
      try {
        if (lstatSync(secretPath).isFile()) value = readFileSync(secretPath, "utf-8").trim();
      } catch {
        // Missing.
      }
      if (!value) {
        refuse(400, { error: "no stored secret" }, { reason: "no_secret", provider: providerId });
        return;
      }
      if (holdsGatewayCredential(value, loaded.config, configPath)) {
        refuse(422, { error: "that is a gateway credential and can" + "\x27t be used as a provider key" }, { reason: "host_only", provider: providerId });
        return;
      }'
run_mutant M38 "the API key route accepted a stored secret holding a gateway credential"

mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '      const read = readProviderSecret(parsed.secret, loaded.config, configPath, paths, { kind: "provider", id: preset.providerId }, { address: parsed.baseUrl, requireBound: false });
      if ("error" in read) {
        refuse(read.status, { error: read.error }, { reason: read.reason, provider: presetId });
        return;
      }
      const value = read.value;' '      const secretPath = resolvePath(`${paths.dataDir}/secrets`, parsed.secret);
      let value = "";
      try {
        if (lstatSync(secretPath).isFile()) value = readFileSync(secretPath, "utf-8").trim();
      } catch {
        // Missing.
      }
      if (!value) {
        refuse(400, { error: "no stored secret" }, { reason: "no_secret", provider: presetId });
        return;
      }
      if (holdsGatewayCredential(value, loaded.config, configPath)) {
        refuse(422, { error: "that is a gateway credential and can" + "\x27t be used as a provider key" }, { reason: "host_only", provider: presetId });
        return;
      }'
run_mutant M39 "provider registration accepted a stored secret holding a gateway credential"

mutate "${DOCTOR}" "findStoredCredentialCopies(keySourceDirs, options.holdsGatewayCredential)" "findStoredCredentialCopies([], options.holdsGatewayCredential)"
run_mutant M40 "the doctor doesn't report p-literal's stored key holding the gateway's credential"

mutate "${GATEWAY_INDEX}" '        return "error" in read && read.reason === "host_only";' "        return false;"
run_mutant M41 "the doctor doesn't report the MCP server's stored token holding the gateway's credential"

mutate "${GATEWAY_INDEX}" '  if (hostCredentialFiles(config, configPath).some((file) => pointsAtSameFile(file, secretPath))) {' '  if (hostCredentialFiles(config, configPath).some((file) => sameFile(file, secretPath))) {'
run_mutant M42 "provider registration didn't refuse a stored secret linking to the missing admin token file"

mutate "${GATEWAY_INDEX}" "    } catch (error) {
      if (!(error instanceof McpRegistryError)) throw error;
    }
    // Per-agent sandboxes (#396)" "    } catch (error) {
      throw error;
    }
    // Per-agent sandboxes (#396)"
run_mutant M43 "the doctor doesn't answer when the MCP server list can't be read"
if anchors_only; then anchors_finish provider-key-sources "exactly once"; fi

echo "== Provider key sources mutation check passed: ${killed} of 43 mutants killed =="
