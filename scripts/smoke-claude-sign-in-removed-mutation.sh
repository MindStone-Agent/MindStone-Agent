#!/usr/bin/env bash
# Mutation check for smoke:claude-sign-in-removed (#497): each mutant below breaks one part of the
# removal, the warning or the Admin's replace path, and the smoke must fail on it with the named
# assertion. A mutant that doesn't build is an error here, never a kill. Run it alone: it rewrites
# source files for a moment and puts every one back (checked by checksum) when it ends, however it ends.
#   M1  `anthropic` is offered again (allow-list)
#   M2  `github-copilot` is offered again (allow-list)
#   M3  the wizard's sign-in hint names Claude Pro/Max again
#   M4  the wizard's provider hint offers a Claude subscription again
#   M5  the auth help lists `auth login anthropic` again
#   M6  a --dry-run skips the refusal
#   M7  doctor's warning removed
#   M8  a stored sign-in is looked for under the wrong type
#   M9  the gateway's startup warning removed
#   M10 the CLI's start warning removed
#   M11 the replace rule widened to every provider
#   M12 the replace rule removed
#   M13 the key checks skipped on the replace path (killed by the credential inside a longer value)
#   M14 the gateway-credential check back to a whole-value compare
#   M15 the Anthropic-sign-in-token check skipped on the replace path
#   M16 the advanced-settings gate skipped
#   M17 the key echoed in the replace answer
#   M18 the key's value written to the audit
#   M19 the replace not audited
#   M20 the sign-in-token refusal points at `mindstone auth login` again
#   M21 doctor's ANTHROPIC_OAUTH_TOKEN check dropped
#   M22 the gateway's startup ANTHROPIC_OAUTH_TOKEN check dropped
#   M23 scripts/pi-agent doesn't load the sign-in filter
#   M24 the sign-in filter offers `anthropic` again
#   M25 the sign-in filter keeps the sign-ins of providers that have models (only the fixed list is filtered)
#   M26 the CLI's setupProviderAuth checks only sign-ins, not the wizard's key options
#   M27 a Claude sign-in token pasted as an API key is accepted
#   M28 ANTHROPIC_OAUTH_TOKEN named as a key's variable is accepted
#   M29 the stored-as-key test widened from "sk-ant-oat" to "sk-ant-" (would flag ordinary keys)
#   M30 doctor's stored-as-key warning dropped
#   M31 the CLI's stored-as-key start warning dropped
#   M32 the gateway's stored-as-key startup warning dropped
#   M33 the Console list no longer shows an env sign-in token as a sign-in
#   M34 bin/mindstone.js keeps an inherited ANTHROPIC_OAUTH_TOKEN
#   M35 `mindstone tui` no longer warns on start
#   M36 doctor reports the stored sign-in at level info, not warn
#   M37 doctor ignores routing.pi.agentDir
#   M38 the CLI start warning ignores routing.pi.agentDir
#   M39 the connector-token value check skipped (a copy under another name is accepted)
#   M40 `auth login Anthropic` (other case) gets the generic refusal
#   M41 the env warning ignores a stored Anthropic entry (says the token keeps working when it isn't used)
#   M42 the env warning ignores ANTHROPIC_AUTH_TOKEN, which Pi reads first
#   M43 the Console list ignores ANTHROPIC_AUTH_TOKEN, which Pi reads first
#   M44 a key saved over an env sign-in token isn't answered as a replace
#   M45 the Console list doesn't flag a sign-in token stored as the key
#   M46 the wizard accepts a variable whose value holds a sign-in token
#   M47 the wizard accepts a variable name that isn't one name
#   M48 a stored reference to a variable holding a sign-in token isn't flagged
#   M49 the stored-key test is a prefix test again, not Pi's contains test
#   M50 install.sh points at scripts/pi-agent again
#   M51 the Console list shows an Anthropic entry of an unknown type as the env sign-in
#   M52 a stored Anthropic key always counts as resolving (an unset variable or an empty key "takes over")
#   M53 doctor no longer reports a stored Anthropic key that resolves to nothing
#   M54 the wizard stores a pasted key unescaped (a "$" or a leading "!" becomes a template or a command)
#   M55 a stored "!command" key counts as not resolving
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-claude-sign-in-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

SIGN_IN="packages/mindstone-core/src/provider/subscription-sign-in.ts"
WIZARD="packages/mindstone-core/src/wizard/config.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
CLI="packages/mindstone-cli/src/index.ts"
GATEWAY_MAIN="packages/mindstone-gateway/src/main.ts"
GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
PI_WRAPPER="scripts/pi-agent"
PI_FILTER="scripts/pi-sign-in-filter.ts"
CLI_BIN="packages/mindstone-cli/bin/mindstone.js"
PROVIDER_AUTH="packages/mindstone-cli/src/provider-auth.ts"
INSTALL_SH="install.sh"
FILES=("${SIGN_IN}" "${WIZARD}" "${DOCTOR}" "${CLI}" "${GATEWAY_MAIN}" "${GATEWAY_INDEX}" "${PI_WRAPPER}" "${PI_FILTER}" "${CLI_BIN}" "${PROVIDER_AUTH}" "${INSTALL_SH}")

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

echo "== Claude sign-in removed mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
anchors_only || echo "-- unmutated: the smoke passes"
anchors_only || SKIP_BUILD=1 ./scripts/smoke-claude-sign-in-removed.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
run_mutant() {
  local id="$1" expected="$2" kind="${3:-package}"
  # The mutant must build (TypeScript type-checks and emits): a broken file is not a kill.
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  if [[ "${kind}" == "package" ]]; then
    # The mutant reached the built files the smoke runs, and only it: the previous mutant is gone.
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  else
    # A script mutant: the wrapper and the bin must parse and the filter must type-check; the packages stay clean.
    bash -n "${PI_WRAPPER}" || { echo "ERROR ${id}: ${PI_WRAPPER} does not parse" >&2; exit 1; }
    node --check "${CLI_BIN}" || { echo "ERROR ${id}: ${CLI_BIN} does not parse" >&2; exit 1; }
    bash -n "${INSTALL_SH}" || { echo "ERROR ${id}: ${INSTALL_SH} does not parse" >&2; exit 1; }
    npx tsc --noEmit --strict --target es2022 --module nodenext --moduleResolution nodenext --types node "${PI_FILTER}" || { echo "ERROR ${id}: ${PI_FILTER} does not type-check" >&2; exit 1; }
    [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: a package build changed for a script mutant" >&2; exit 1; }
  fi
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-claude-sign-in-removed.sh 2>&1)" || status=$?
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

mutate "${SIGN_IN}" 'SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string[] = ["openai-codex"];' 'SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string[] = ["openai-codex", "anthropic"];'
run_mutant M1 "cli\.refuse\.anthropic"

mutate "${SIGN_IN}" 'SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string[] = ["openai-codex"];' 'SUBSCRIPTION_SIGN_IN_PROVIDERS: readonly string[] = ["openai-codex", "github-copilot"];'
run_mutant M2 "wizard\.copilot\.noSignIn"

mutate "${WIZARD}" 'hint: "ChatGPT Plus/Pro; MindStone connects it here" }' 'hint: "ChatGPT Plus/Pro, Claude Pro/Max, or Copilot; MindStone connects it here" }'
run_mutant M3 "wizard\.codex\.hintNoClaude"

mutate "${WIZARD}" '  if (providerId === "anthropic") return "API key";' '  if (providerId === "anthropic") return "Claude subscription OAuth or API key";'
run_mutant M4 "wizard\.anthropic\.providerHint"

mutate "${CLI}" '        "  mindstone auth login openai-codex",
        "",
        "Notes:",' '        "  mindstone auth login openai-codex",
        "  mindstone auth login anthropic",
        "",
        "Notes:",'
run_mutant M5 "help\.auth\.noAnthropic"

mutate "${PROVIDER_AUTH}" '  if (refusal) throw new Error(refusal);' '  if (refusal && !options.dryRun) throw new Error(refusal);'
run_mutant M6 "cli\.refuse\.anthropicDryRun"

mutate "${DOCTOR}" '      check(checks, "warn", "provider.anthropicSignIn", "Claude subscription sign-in is no longer offered", ANTHROPIC_SIGN_IN_WARNING);' '      void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M7 "doctor\.warn"

mutate "${SIGN_IN}" '  return anthropicAuthEntry(agentDir)?.type === "oauth";' '  return anthropicAuthEntry(agentDir)?.type === "api_key";'
run_mutant M8 "doctor\.warn"

mutate "${GATEWAY_MAIN}" 'console.warn(`[mindstone] WARNING: ${ANTHROPIC_SIGN_IN_WARNING}`);' 'void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M9 "gateway\.startup\.warn"

mutate "${CLI}" 'process.stderr.write(`WARNING: ${ANTHROPIC_SIGN_IN_WARNING}\n`);' 'void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M10 "cli\.chatStart\.warn"

mutate "${GATEWAY_INDEX}" '{ replaceSignIn: providerId === "anthropic" }' '{ replaceSignIn: true }'
run_mutant M11 "replace\.otherProvider409"

mutate "${GATEWAY_INDEX}" '{ replaceSignIn: providerId === "anthropic" }' '{ replaceSignIn: false }'
run_mutant M12 "replace\.ok"

# The route reads the secret through readProviderSecret (#503): M13 skips it, and every check in it, for anthropic.
mutate "${GATEWAY_INDEX}" '      const read = readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: providerId }, { address: providerSendAddress(agentDir, providerId), requireBound: false });' '      const read = providerId === "anthropic" ? { value: readFileSync(resolvePath(`${paths.dataDir}/secrets`, secret), "utf-8").trim(), path: "" } : readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: providerId }, { address: providerSendAddress(agentDir, providerId), requireBound: false });'
run_mutant M13 "replace\.refused\.gatewayCredentialInside"

# M14: readProviderSecret's shared check back to a whole-value compare (holdsGatewayCredential, imported for it).
mutate "${GATEWAY_INDEX}" 'import { carriesGatewayCredential, gatewayCredentialEnvNames, hostCredentialFiles } from "./gateway-credentials.js";' 'import { carriesGatewayCredential, gatewayCredentialEnvNames, holdsGatewayCredential, hostCredentialFiles } from "./gateway-credentials.js";'
mutate "${GATEWAY_INDEX}" '  if (carriesGatewayCredential(value, config, configPath)) {' '  if (holdsGatewayCredential(value, config, configPath)) {'
run_mutant M14 "replace\.refused\.gatewayCredentialInside"

mutate "${GATEWAY_INDEX}" '      if (value.includes("sk-ant-oat")) {' '      if (providerId !== "anthropic" && value.includes("sk-ant-oat")) {'
run_mutant M15 "replace\.refused\.signInToken"

mutate "${GATEWAY_INDEX}" "      if (!readAdminPermissions(paths.dataDir).advancedSettings) {
        refuse(403, { error: \"setting a provider's API key needs the advanced-settings permission\" }" "      if (false) {
        refuse(403, { error: \"setting a provider's API key needs the advanced-settings permission\" }"
run_mutant M16 "replace\.needsAdvanced"

mutate "${GATEWAY_INDEX}" 'note: "anthropic oauth replaced by api key" });
        sendJson(res, 200, { ok: true, providerId, auth: "stored key", replacedSignIn: true });' 'note: "anthropic oauth replaced by api key" });
        sendJson(res, 200, { ok: true, providerId, auth: "stored key", replacedSignIn: true, key: value });'
run_mutant M17 "replace\.noEcho"

mutate "${GATEWAY_INDEX}" 'note: "anthropic oauth replaced by api key" });' 'note: "anthropic oauth replaced by api key", key: value });'
run_mutant M18 "replace\.auditNoValue"

mutate "${GATEWAY_INDEX}" '        appendAdminAudit(paths.dataDir, { userId, action: "provider_sign_in_replaced", provider: providerId, keySource: `secret:${secret}`, note: "anthropic oauth replaced by api key" });
' ''
run_mutant M19 "replace\.audited"

mutate "${GATEWAY_INDEX}" 'not an API key; store an Anthropic API key instead" }' 'not an API key; sign in on the gateway host with mindstone auth login, or store an API key" }'
run_mutant M20 "replace\.refused\.newText"

mutate "${DOCTOR}" '    if (anthropicSignInTokenInEnv(env)) {' '    if (false && anthropicSignInTokenInEnv(env)) {'
run_mutant M21 "doctor\.envWarn"

mutate "${GATEWAY_MAIN}" '  if (anthropicSignInTokenInEnv()) console.warn(' '  if (false && anthropicSignInTokenInEnv()) console.warn('
run_mutant M22 "gateway\.startup\.envWarn"

mutate "${PI_WRAPPER}" 'exec node "${PI_CLI}" --extension "${SCRIPT_DIR}/pi-sign-in-filter.ts" "$@"' 'exec node "${PI_CLI}" "$@"'
run_mutant M23 "piAgent\.noClaudeSignIn" script

mutate "${PI_FILTER}" 'const OFFERED_SIGN_INS = new Set(["openai-codex"]);' 'const OFFERED_SIGN_INS = new Set(["openai-codex", "anthropic"]);'
run_mutant M24 "piAgent\.noClaudeSignIn" script

mutate "${PI_FILTER}" 'const KNOWN_SIGN_IN_PROVIDERS = ["anthropic", "github-copilot", "kimi-coding", "meta", "openrouter", "openrouter-images", "radius", "xai"];' 'const KNOWN_SIGN_IN_PROVIDERS = ["anthropic"];'
mutate "${PI_FILTER}" '    for (const model of ctx.modelRegistry.getAll()) ids.add(model.provider);
' ''
run_mutant M25 "piAgent\.noOtherSignIns" script

mutate "${PROVIDER_AUTH}" '  const refusal = providerAuthSetupRefusal(request);' '  const refusal = request.mode === "login" ? providerAuthSetupRefusal(request) : undefined;'
run_mutant M26 "wizardKey\.refuse\.token"

mutate "${SIGN_IN}" '  if (request.mode === "api_key" && request.apiKey.includes(SIGN_IN_TOKEN_MARK)) {' '  if (request.mode === "api_key" && request.apiKey.includes("sk-ant-oat-never")) {'
run_mutant M27 "wizardKey\.refuse\.token"

mutate "${SIGN_IN}" '    if (name === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken(name, env)) {' '    if (name === "NEVER_SET_497" || envHoldsSignInToken(name, env)) {'
run_mutant M28 "wizardKey\.refuse\.envName"

mutate "${SIGN_IN}" '  if (trimmed.includes(SIGN_IN_TOKEN_MARK)) return true;' '  if (trimmed.includes("sk-ant-")) return true;'
run_mutant M29 "asKey\.noWarnOnApiKey"

mutate "${DOCTOR}" '    if (anthropicSignInTokenStoredAsKey(signInDir, env)) {' '    if (false && anthropicSignInTokenStoredAsKey(signInDir, env)) {'
run_mutant M30 "asKey\.doctor\.warn"

mutate "${CLI}" '  if (anthropicSignInTokenStoredAsKey(agentDir)) process.stderr.write(' '  if (false && anthropicSignInTokenStoredAsKey(agentDir)) process.stderr.write('
run_mutant M31 "asKey\.chatStart\.warn"

mutate "${GATEWAY_MAIN}" '  if (anthropicSignInTokenStoredAsKey(agentDir)) console.warn(' '  if (false && anthropicSignInTokenStoredAsKey(agentDir)) console.warn('
run_mutant M32 "asKey\.gateway\.warn"

mutate "${GATEWAY_INDEX}" '  if (env === "ANTHROPIC_API_KEY" && anthropicSignInTokenInEnv()) return "signed in (OAuth)";' '  if (false && env === "ANTHROPIC_API_KEY" && anthropicSignInTokenInEnv()) return "signed in (OAuth)";'
run_mutant M33 "console\.envSignInShown"

mutate "${CLI_BIN}" '      "ANTHROPIC_OAUTH_TOKEN",
' ''
run_mutant M34 "bin\.scrubsSignInToken" script

mutate "${CLI}" '  if (command === "chat" || command === "tui") warnStoredAnthropicSignIn();' '  if (command === "chat") warnStoredAnthropicSignIn();'
run_mutant M35 "cli\.tuiStart\.warn"

mutate "${DOCTOR}" '      check(checks, "warn", "provider.anthropicSignIn", ' '      check(checks, "info", "provider.anthropicSignIn", '
run_mutant M36 "doctor\.warnLevel"

mutate "${DOCTOR}" '    const signInDir = configuredDir ?? paths.piAgentDir;' '    const signInDir = configuredDir === "" ? configuredDir : paths.piAgentDir;'
run_mutant M37 "agentDir\.doctor\.warn"

mutate "${CLI}" '  const agentDir = resolve(paths.root, loaded.config?.routing?.pi?.agentDir ?? paths.piAgentDir);
  if (anthropicSignInStored(agentDir))' '  const agentDir = resolve(paths.root, loaded.error ? paths.piAgentDir : paths.piAgentDir);
  if (anthropicSignInStored(agentDir))'
run_mutant M38 "agentDir\.chatStart\.warn"

mutate "${GATEWAY_INDEX}" '      if (connectorValues.some((token) => token.length > 0 && token === value)) {' '      if (false && connectorValues.some((token) => token.length > 0 && token === value)) {'
run_mutant M39 "replace\.refused\.connectorTokenCopy"

mutate "${SIGN_IN}" '  if (providerId.trim().toLowerCase() === "anthropic") {' '  if (providerId === "anthropic") {'
run_mutant M40 "cli\.refuse\.anthropicMixedCase"

mutate "${SIGN_IN}" '  const storedTakesOver = entry !== undefined && (entry.type !== "api_key" || storedKeyResolves(entry.key, env, entry.env));' '  const storedTakesOver = entry !== undefined && entry.type === "never";'
run_mutant M41 "gateway\.startup\.envUnused"

mutate "${SIGN_IN}" 'authToken.trim() !== "");' 'authToken.trim() === "never");'
run_mutant M42 "gateway\.startup\.envUnusedAuth"

mutate "${GATEWAY_INDEX}" '  if (env === "ANTHROPIC_API_KEY" && process.env.ANTHROPIC_AUTH_TOKEN?.trim()) return "env: ANTHROPIC_AUTH_TOKEN";' '  if (env === "ANTHROPIC_API_KEY" && process.env.ANTHROPIC_AUTH_TOKEN_NEVER?.trim()) return "env: ANTHROPIC_AUTH_TOKEN";'
run_mutant M43 "console\.authTokenWins"

mutate "${GATEWAY_INDEX}" '      if (signInTokenBefore) {' '      if (false && signInTokenBefore) {'
run_mutant M44 "console\.envReplaceIsReplace"

mutate "${GATEWAY_INDEX}" 'apiKeyIsSignInToken(credential.key)) return "signed in (OAuth)";' 'apiKeyIsSignInToken("")) return "signed in (OAuth)";'
run_mutant M45 "console\.asKeyShown"

mutate "${SIGN_IN}" '    if (name === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken(name, env)) {' '    if (name === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken("NEVER_SET_497", env)) {'
run_mutant M46 "wizardKey\.refuse\.envValue"

mutate "${SIGN_IN}" '    if (!ENV_NAME.test(name)) return' '    if (!ENV_NAME.test("ok")) return'
run_mutant M47 "wizardKey\.refuse\.badName"

mutate "${SIGN_IN}" '(reference[1] === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken(reference[1]!, env))' '(reference[1] === ANTHROPIC_OAUTH_TOKEN_ENV || envHoldsSignInToken("NEVER_SET_497", env))'
run_mutant M48 "asKey\.varRef\.warn"

mutate "${SIGN_IN}" '  if (trimmed.includes(SIGN_IN_TOKEN_MARK)) return true;' '  if (trimmed.startsWith(SIGN_IN_TOKEN_MARK)) return true;'
run_mutant M49 "asKey\.containsWarn"

mutate "${INSTALL_SH}" '  ${MINDSTONE_CMD} auth login openai-codex
' '  cd ${INSTALL_DIR}
  ./scripts/pi-agent
  /login openai-codex
'
run_mutant M50 "docs\.installNoPiAgent" script

mutate "${GATEWAY_INDEX}" '  } else if (credential && typeof credential === "object") {' '  } else if (credential && typeof credential === "object" && credential.type === "never") {'
run_mutant M51 "console\.unknownTypeNull"

mutate "${SIGN_IN}" '  if (typeof key !== "string" || key === "") return false;' '  if (typeof key !== "string" || key === "") return true;'
mutate "${SIGN_IN}" '    if (value === undefined) return false;' '    if (value === undefined) return true;'
run_mutant M52 "unresolved\.ref\.console"

mutate "${DOCTOR}" '    if (unresolvedKey) {' '    if (unresolvedKey && unresolvedKey.unsetNames.length < 0) {'
run_mutant M53 "unresolved\.ref\.doctor"

mutate "${PROVIDER_AUTH}" '    : { type: "api_key", key: literalConfigValue(request.apiKey) };' '    : { type: "api_key", key: literalConfigValue(request.apiKey).replace(/^\$!/, "!").replace(/\$\$/g, "$") };'
run_mutant M54 "wizardKey\.escapesBang"

mutate "${SIGN_IN}" '  if (key.startsWith("!")) return true;' '  if (key.startsWith("!")) return false;'
run_mutant M55 "unresolved\.bang\.takesOver"
if anchors_only; then anchors_finish claude-sign-in-removed "exactly once"; fi

echo "== Claude sign-in removed mutation check passed: ${killed} of 55 mutants killed =="
