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
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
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
FILES=("${SIGN_IN}" "${WIZARD}" "${DOCTOR}" "${CLI}" "${GATEWAY_MAIN}" "${GATEWAY_INDEX}" "${PI_WRAPPER}" "${PI_FILTER}")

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

echo "== Claude sign-in removed mutation check =="
build >/dev/null
CLEAN_BUILT="$(built_sum)"
echo "-- unmutated: the smoke passes"
SKIP_BUILD=1 ./scripts/smoke-claude-sign-in-removed.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
run_mutant() {
  local id="$1" expected="$2" kind="${3:-package}"
  # The mutant must build (TypeScript type-checks and emits): a broken file is not a kill.
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  if [[ "${kind}" == "package" ]]; then
    # The mutant reached the built files the smoke runs, and only it: the previous mutant is gone.
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  else
    # A script mutant: the wrapper must parse and the filter must type-check; the packages stay clean.
    bash -n "${PI_WRAPPER}" || { echo "ERROR ${id}: ${PI_WRAPPER} does not parse" >&2; exit 1; }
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

mutate "${CLI}" '    if (refusal) throw new Error(refusal);' '    if (refusal && !options.dryRun) throw new Error(refusal);'
run_mutant M6 "cli\.refuse\.anthropicDryRun"

mutate "${DOCTOR}" '      check(checks, "warn", "provider.anthropicSignIn", "Claude subscription sign-in is no longer offered", ANTHROPIC_SIGN_IN_WARNING);' '      void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M7 "doctor\.warn"

mutate "${SIGN_IN}" '    return !!entry && typeof entry === "object" && entry.type === "oauth";' '    return !!entry && typeof entry === "object" && entry.type === "api_key";'
run_mutant M8 "doctor\.warn"

mutate "${GATEWAY_MAIN}" '    console.warn(`[mindstone] WARNING: ${ANTHROPIC_SIGN_IN_WARNING}`);' '    void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M9 "gateway\.startup\.warn"

mutate "${CLI}" '    process.stderr.write(`WARNING: ${ANTHROPIC_SIGN_IN_WARNING}\n`);' '    void ANTHROPIC_SIGN_IN_WARNING;'
run_mutant M10 "cli\.chatStart\.warn"

mutate "${GATEWAY_INDEX}" '{ replaceSignIn: providerId === "anthropic" }' '{ replaceSignIn: true }'
run_mutant M11 "replace\.otherProvider409"

mutate "${GATEWAY_INDEX}" '{ replaceSignIn: providerId === "anthropic" }' '{ replaceSignIn: false }'
run_mutant M12 "replace\.ok"

mutate "${GATEWAY_INDEX}" '      if (carriesGatewayCredential(value, loaded.config, configPath)) {
        refuseHostCredential();' '      if (providerId !== "anthropic" && carriesGatewayCredential(value, loaded.config, configPath)) {
        refuseHostCredential();'
run_mutant M13 "replace\.refused\.gatewayCredentialInside"

mutate "${GATEWAY_INDEX}" '      if (carriesGatewayCredential(value, loaded.config, configPath)) {
        refuseHostCredential();' '      if (holdsGatewayCredential(value, loaded.config, configPath)) {
        refuseHostCredential();'
run_mutant M14 "replace\.refused\.gatewayCredentialInside"

mutate "${GATEWAY_INDEX}" '      if (value.includes("sk-ant-oat")) {' '      if (providerId !== "anthropic" && value.includes("sk-ant-oat")) {'
run_mutant M15 "replace\.refused\.signInToken"

mutate "${GATEWAY_INDEX}" "      if (!readAdminPermissions(paths.dataDir).advancedSettings) {
        refuse(403, { error: \"setting a provider's API key needs the advanced-settings permission\" }" "      if (false) {
        refuse(403, { error: \"setting a provider's API key needs the advanced-settings permission\" }"
run_mutant M16 "replace\.needsAdvanced"

mutate "${GATEWAY_INDEX}" '        sendJson(res, 200, { ok: true, providerId, auth: "stored key", replacedSignIn: true });' '        sendJson(res, 200, { ok: true, providerId, auth: "stored key", replacedSignIn: true, key: value });'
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

echo "== Claude sign-in removed mutation check passed: ${killed} of 25 mutants killed =="
