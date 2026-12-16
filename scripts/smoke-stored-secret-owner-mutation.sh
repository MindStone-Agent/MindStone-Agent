#!/usr/bin/env bash
# Mutation check for smoke:stored-secret-owner: each mutant below removes one layer of the stored secret ownership
# rule (or one of the smoke's own guards), and the smoke must fail on it with the named check. A mutant that doesn't
# build or parse is an error here, never a kill; so is a smoke that is stopped or times out. Run it alone: it
# rewrites source files, the smoke and the built Pi base for a moment and puts every one back (checked by checksum)
# when it ends, however it ends.
#   S1 registration: the shared stored-secret reader no longer applies the rule (local, Ollama Cloud, enterprise,
#      hosted, MCP)
#   S2 the model listing (core's probe) sends another owner's value
#   S3 the request path (the gateway's policy in Pi's resolver) allows every literal
#   S4 the provider Test and chat turns (the gateway's check before a call) no longer refuse a copy
#   S5 the doctor no longer names an entry holding another owner's secret
#   S6 storing a secret records no owner
#   S7 an owner is read from the name only, never from the record
#   D1 the doctor reports a store it couldn't read as clean
#   E1 an enterprise registration's secrets are checked as another endpoint's
#   H1 a hosted provider's key is checked as another provider's
#   M1 an MCP server's save checks its secret as a provider's
#   W1 the web search key's setting no longer applies the rule
#   P1 the Pi base no longer says it asks about literal values (the gateway must fail closed)
#   G1 the smoke stores nothing through the API (its own-secret path would never send a value)
# MUTANT_ONLY="S1 S4" runs just those (exact ids; an id that matches no mutant is an error), and SKIP_UNMUTATED=1
# skips the unmutated run, so the set can be split across several runs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-secret-owner-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
GATEWAY_POLICY="packages/mindstone-gateway/src/provider-key-sources.ts"
CORE_PROBE="packages/mindstone-core/src/provider/local-models.ts"
CORE_OWNERS="packages/mindstone-core/src/security/secret-owners.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
EMBEDDING="packages/mindstone-core/src/memory/embedding.ts"
SMOKE="scripts/smoke-stored-secret-owner.sh"
PI_RESOLVER="vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"
FILES=("${GATEWAY_INDEX}" "${GATEWAY_POLICY}" "${CORE_PROBE}" "${CORE_OWNERS}" "${DOCTOR}" "${EMBEDDING}" "${SMOKE}" "${PI_RESOLVER}")

if [[ ! -f "${PI_RESOLVER}" ]]; then echo "build the Pi base first: npm run build:pi" >&2; exit 1; fi
for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { { find packages/*/dist -name '*.js' -type f; echo "${PI_RESOLVER}"; } | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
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
trap 'exit 130' INT TERM ALRM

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

echo "== Stored secret ownership mutation check =="
build >/dev/null
CLEAN_BUILT="$(built_sum)"
if [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-stored-secret-owner.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="S1 S2 S3 S4 S5 S6 S7 D1 E1 H1 M1 W1 P1 G1 X1 Y1 B1"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
# $3 "smoke": the mutant is in the smoke itself; "pi": in the built Pi base (nothing built from source changes).
run_mutant() {
  local id="$1" expected="$2" where="${3:-source}"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  node --check "${PI_RESOLVER}" || { echo "ERROR ${id}: ${PI_RESOLVER} does not parse" >&2; exit 1; }
  bash -n "${SMOKE}" || { echo "ERROR ${id}: the smoke does not parse" >&2; exit 1; }
  if [[ "${where}" == "smoke" ]]; then
    cmp -s "${SMOKE}" "${BACKUP}/${SMOKE}" && { echo "ERROR ${id}: the mutant did not change the smoke" >&2; exit 1; }
  else
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  fi
  local out status=0
  out="$(SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-stored-secret-owner.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  # The smoke ends with its own summary line when it ran to the end; anything else (stopped, timed out) is no kill.
  if ! grep -q "== Stored secret ownership smoke test: [0-9]* failing check group(s) ==" <<<"${out}"; then echo "ERROR ${id}: the smoke did not run to its end (status ${status}): not a kill" >&2; tail -5 <<<"${out}" >&2; exit 1; fi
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

mutate "${GATEWAY_INDEX}" '  if (ownerRefusal) return { status: 422, error: ownerRefusal, reason: "secret_owner" };' '  if (ownerRefusal && user.kind === "web-search") return { status: 422, error: ownerRefusal, reason: "secret_owner" };'
run_mutant S1 "registration: local-openai with provider-openai.key \(models\) was not refused with 422"

mutate "${CORE_PROBE}" '    if (copy) return { ok: false,' '    if (copy && params.providerId === "-") return { ok: false,'
run_mutant S2 "probe: local-openai with the value of provider-openai.key: the listing sent Authorization"

mutate "${GATEWAY_POLICY}" '    if (source.kind === "literal") return literalCopyRefusal(providerId, source.value) === undefined;' '    if (source.kind === "literal") return literalCopyRefusal(providerId, source.value) === undefined || source.kind.length > 0;'
run_mutant S3 "sink: local-openai literal copy of provider-openai.key: the resolver resolved it"

mutate "${GATEWAY_POLICY}" '  if (owned) return owned;' '  if (owned && providerId === "-") return owned;'
run_mutant S4 "\[auth.json env copy of a connector token\] enterprise-bedrock: Test: the refusal doesn't give the rule and the fix"

mutate "${DOCTOR}" '    for (const entry of found.entries) {' '    for (const entry of found.entries.filter((item) => item.providerId === "-")) {'
run_mutant S5 "local-openai: doctor: no line names the entry"

mutate "${GATEWAY_INDEX}" '        recordSecretOwner(paths.dataDir, name, ownerChoice.owner ?? (targetExists ? "keep" : "none"));' '        recordSecretOwner(paths.dataDir, name, targetExists ? "keep" : "none");'
run_mutant S6 "own lmstudio \(own.secret\): registration refused"

mutate "${CORE_OWNERS}" '  return recorded ?? secretOwnerFromName(name);' '  return recorded === undefined ? secretOwnerFromName(name) : secretOwnerFromName(name);'
run_mutant S7 "own lmstudio \(own.secret\): registration refused"

mutate "${DOCTOR}" '    if (couldNot.length) {' '    if (couldNot.length < 0) {'
run_mutant D1 "unreadable: doctor: the ownership line doesn't say it couldn't check"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(name, loaded.config, configPath, paths, { kind: "provider", id: info.providerId });' 'readProviderSecret(name, loaded.config, configPath, paths, { kind: "provider", id: name.replace(/\..*$/, "") });'
run_mutant E1 "registration: enterprise-openai with its key from enterprise-azure.secret \(models\) was not refused with 422"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: providerId });' 'readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: secret.replace(/^provider-|\.key$/g, "") });'
run_mutant H1 "hosted: anthropic with provider-openai.key was not refused with 422 and the rule"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "mcp", id: serverId });' 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "provider", id: "openai" });'
run_mutant M1 "MCP: server other with provider-openai.key was not refused with 422, the rule and the fix"

mutate "${GATEWAY_INDEX}" '        if (webSecret && ownerRefusal) {' '        if (webSecret && ownerRefusal && webSecret === "-") {'
run_mutant W1 "web search: the key set to provider-openai.key was not refused with 422 and the rule"

mutate "${PI_RESOLVER}" 'export const configValuePolicySeesLiterals = true;' 'export const configValuePolicySeesLiterals = false;'
run_mutant P1 "own local-openai \(local-openai.key\): Test failed" pi

mutate "${SMOKE}" '  if (direct.has(name)) continue;' '  if (direct.has(name) || name.length > 0) continue;'
run_mutant G1 "own local-openai \(local-openai.key\): registration refused" smoke

mutate "${EMBEDDING}" '    const unavailable = "error" in endpoint ? endpoint.error : ownerRefusal;' '    const unavailable = "error" in endpoint ? endpoint.error : (ownerRefusal ?? undefined) && undefined;'
run_mutant X1 "enterprise-openai: embedding: the endpoint was asked"

mutate "${GATEWAY_INDEX}" '    if (storedSecretNameExact(paths.dataDir, name) && lstatSync(secretPath).isFile())' '    if ((storedSecretNameExact(paths.dataDir, name) || name.length > 0) && lstatSync(secretPath).isFile())'
run_mutant Y1 "case: MCP server evil with mcp-evil.token beside MCP-Evil.token was not refused with 400"

mutate "${GATEWAY_INDEX}" '        assertSecretRecordsWritable(paths.dataDir);
      } catch (error) {
        refuse(409, { error: error instanceof Error ? error.message : "the recorded secret owners can'"'"'t be read" }, { reason: "records_unreadable", secret: name });
        return;
      }
      mkdirSync(secretsDir' '        if (name.length < 0) assertSecretRecordsWritable(paths.dataDir);
      } catch (error) {
        refuse(409, { error: error instanceof Error ? error.message : "the recorded secret owners can'"'"'t be read" }, { reason: "records_unreadable", secret: name });
        return;
      }
      mkdirSync(secretsDir'
run_mutant B1 "unreadable records \\(unparseable\\): a store was not refused with 409"

[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== Stored secret ownership mutation check passed: ${killed} of ${TOTAL} mutants killed =="
