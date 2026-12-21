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
#   X1 memory embedding with an enterprise endpoint no longer applies the rule
#   Y1 a stored secret's name is no longer matched exactly (case included), nor refused when it can't be confirmed
#   B1 storing a secret no longer refuses an owner records file it can't read
#   RA an MCP tool call reads its token without the rule
#   RB the doctor no longer names an MCP server whose token is another owner's
#   RC web search use reads its key without the rule
#   RP the doctor's web search probe reads its key without the rule
#   BR a registration may point a bound secret at another address
#   BP the model listing sends a provider's own key to another address
#   BT the Test and chat turns send a provider's own value to another address
#   BS the request path (Pi's resolver) sends a provider's own literal to another address
#   BE memory embedding sends an endpoint's own key to another address
#   BD the doctor no longer names a provider's own key bound to another address
#   BU a key never bound to an address is used outside a registration
#   BMS an MCP server's save may point its token at another address
#   BMD MCP discover sends a token to another address
#   BMC an MCP tool call reads its token for another address
#   BW web search reads a key bound to another address
#   K1 a provider's answer in an error is shown past its old bound
#   A1 a refused provider is listed as available
#   V1 a Vertex service account copy is no longer matched by value
#   CR a connector reads a credential file that is another owner's stored secret (resolveConnectorCredential)
#   CI a link to a stored secret from outside the secrets folder is no longer that secret
#   CS Synapse reads a token file that is another owner's stored secret
#   CA Synapse reads its token without checking the address it was entered for
#   CB Synapse's start no longer binds its token to its address
#   CU the upgrade step no longer adopts a connector's token with no owner
#   CD the doctor no longer names a connector's credential file it doesn't read
#   MB1 a model's own baseUrl is left out of where the provider sends
#   MB2 AZURE_OPENAI_BASE_URL taken as the address for every API, not Azure's alone
#   MB3 a "{location}" template read as Vertex's host for every API, not Vertex's alone
#   RV1 the port is dropped from an address
#   RV4 storing a key again keeps the address it was bound to
#   RV5 the upgrade step binds a secret its user doesn't own
#   RV6 a refusal followed by other text is shown with that text
#   RV7 names in a message are not bounded
#   RX a registration binds its key only after its model listing (not before anything is sent)
#   RX2 a registration whose listing fails takes back a binding another registration has used since
#   RM3 the local preset route keeps its binding after a failed listing
#   RM4 the enterprise route keeps its binding after a failed listing
#   RM1 a connector's file is checked by one of its names only (an alias of the hosted key's file is read)
#   RM5 an Azure resource name in the provider's env isn't where it sends
#   RM6 Bedrock sends to its baseUrl's region, never to a region set in the env
#   RM8 a hosted provider sending to more than one address may have its key set
#   RM11 the doctor checks a connector's tokenFile only, not its other file settings
#   RN1 a secrets folder that can't be listed makes a path inside it "not a stored secret"
#   RN2 an alias of a file with an owner is adopted when the rule arrives
#   EG the gateway doesn't install the outbound guard (neither at its start nor where Pi is first run)
#   SR /admin/models doesn't show a refusal at the network
#   MO1 a sign-in (OAuth) entry's tokens aren't checked before sending (the outbound guard must still hold)
#   MB4 a Bedrock proxy in the provider's env isn't an address (the outbound guard must still hold)
#   UG one stored secret that can't be read refuses every request at the network again (the whole store fails closed)
#   UC one stored secret that can't be read holds back every provider's values again, not only its owner's
#   UN the owner of a stored secret that can't be read isn't held back
#   UK a value read before its file became unreadable is dropped
#   UF a secrets folder that can't be listed drops the values read before
#   UD the doctor doesn't name a stored secret that can't be read
#   UL the doctor doesn't name a secrets folder that can't be listed
#   Y2 storing a secret takes a name the filesystem folds onto another stored secret's as one nothing is stored under
#   Y6 removing a secret takes such a name as one nothing is stored under
#   Y3 a name the filesystem folds is reported as one nothing is stored under (storedSecretNameState)
#   Y4 a connector reads a stored secret whose name can't be confirmed (the folder can't be listed)
#   Y5 the upgrade step binds a name no file is stored under exactly
#   Y7 the web search setting binds a name no file is stored under exactly
#   PU1 storing a secret refuses only a folded name, not one it can't confirm (the folder can't be listed or searched)
#   PU2 removing a secret refuses only a folded name, not one it can't confirm
#   PU3 a name a folder that can't be searched doesn't list is reported as one nothing is stored under
#   UB a host-made file named like the unconfirmed label is called unlistable in a folder that can be listed
#   N3 the doctor's candidate name drops the compatibility forms (NFKC), so a twin in those letters isn't named
# Not mutated: an MCP server's save checks its secret's exact name again inside the admin lock, just before it binds
# it. That check only matters when the folder changes between the read and the lock (a race), which no smoke can
# arrange in order, so no mutant stands for it.
# A mutant with a fourth argument must also not fail that check: for MO1 and MB4, nothing reaches the other address
# or the proxy, which shows the outbound guard alone holds when the check before sending is gone. A fifth argument
# lists more checks (one pattern a line) that must each fail too: Y2 and Y6 are killed only when the disk-state and
# send checks fail as well as the status. A sixth, "folding", marks a mutant that only a filesystem which folds names
# can show (the smoke prints FOLDING_DISK): where it prints FOLDING_DISK=0 the mutant is reported NOT RUN, never killed.
# MUTANT_ONLY="S1 S4" runs just those (exact ids; an id that matches no mutant is an error), and SKIP_UNMUTATED=1
# skips the unmutated run, so the set can be split across several runs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-secret-owner-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
GATEWAY_POLICY="packages/mindstone-gateway/src/provider-key-sources.ts"
PI_PROVIDER="packages/mindstone-gateway/src/pi-provider.ts"
CORE_PROBE="packages/mindstone-core/src/provider/local-models.ts"
CORE_OWNERS="packages/mindstone-core/src/security/secret-owners.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
EMBEDDING="packages/mindstone-core/src/memory/embedding.ts"
CREDENTIALS="packages/mindstone-core/src/channels/credentials.ts"
SHOWN="packages/mindstone-core/src/security/shown.ts"
SYNAPSE="packages/mindstone-gateway/src/connectors/synapse.ts"
SMOKE="scripts/smoke-stored-secret-owner.sh"
PI_RESOLVER="vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"
KEY_SOURCES="packages/mindstone-core/src/provider/key-sources.ts"
REDIRECT_GUARD="packages/mindstone-gateway/src/enterprise-redirect-guard.ts"
EGRESS_GUARD="packages/mindstone-gateway/src/egress-guard.ts"
FILES=("${EGRESS_GUARD}" "${REDIRECT_GUARD}" "${GATEWAY_INDEX}" "${GATEWAY_POLICY}" "${PI_PROVIDER}" "${CORE_PROBE}" "${CORE_OWNERS}" "${DOCTOR}" "${EMBEDDING}" "${CREDENTIALS}" "${SHOWN}" "${SYNAPSE}" "${SMOKE}" "${PI_RESOLVER}" "${KEY_SOURCES}")

if anchors_only; then anchors_need_built stored-secret-owner "${PI_RESOLVER}"; fi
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
if anchors_only; then trap 'rm -rf "${BACKUP}"' EXIT; else trap cleanup EXIT; fi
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
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-stored-secret-owner.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="S1 S2 S3 S4 S5 S6 S7 D1 E1 H1 M1 W1 P1 G1 X1 Y1 Y2 Y6 Y3 Y4 Y5 Y7 B1 RA RB RC RP BR BP BT BS BE BD BU BMS BMD BMC BW K1 A1 V1 CR CI CS CA CB CU CD MB1 MB2 MB3 RV1 RV4 RV5 RV6 RV7 RX RX2 RM3 RM4 RM1 RM5 RM6 RM8 RM11 RN1 RN2 EG SR MO1 MB4 UG UC UN UK UF UD UL PU1 PU2 PU3 N3 UB"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
notrun=0
# $3 "smoke": the mutant is in the smoke itself; "pi": in the built Pi base (nothing built from source changes).
run_mutant() {
  local id="$1" expected="$2" where="${3:-source}" forbidden="${4:-}" also="${5:-}" needs="${6:-}"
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
  if [[ "${needs}" == "folding" ]]; then
    if grep -q "twin: FOLDING_DISK=0" <<<"${out}"; then
      echo "NOT RUN ${id}: this filesystem doesn't fold names (FOLDING_DISK=0), so nothing here can show this mutant"
      notrun=$((notrun + 1))
      restore
      build >/dev/null
      [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
      return 0
    fi
    grep -q "twin: FOLDING_DISK=1" <<<"${out}" || { echo "ERROR ${id}: the smoke printed no FOLDING_DISK line, so the twin checks didn't run" >&2; exit 1; }
  fi
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  # The smoke ends with its own summary line when it ran to the end; anything else (stopped, timed out) is no kill.
  if ! grep -q "== Stored secret ownership smoke test: [0-9]* failing check group(s) ==" <<<"${out}"; then echo "ERROR ${id}: the smoke did not run to its end (status ${status}): not a kill" >&2; tail -5 <<<"${out}" >&2; exit 1; fi
  if ! grep -Eq "${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected check /${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  if [[ -n "${also}" ]]; then
    local pattern
    while IFS= read -r pattern; do
      [[ -n "${pattern}" ]] || continue
      if ! grep -Eq "${pattern}" <<<"${out}"; then
        echo "SURVIVED-PARTLY ${id}: killed by /${expected}/, but /${pattern}/ didn't fail" >&2
        grep -E "^FAIL" <<<"${out}" | head -20 >&2
        exit 1
      fi
    done <<<"${also}"
  fi
  if [[ -n "${forbidden}" ]] && grep -Eq "${forbidden}" <<<"${out}"; then
    echo "SURVIVED-BEHIND ${id}: killed by its check, but /${forbidden}/ failed too: the outbound guard didn't hold" >&2
    grep -Em3 "${forbidden}" <<<"${out}" >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "${expected}" <<<"${out}" | cut -c1-200)"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}

if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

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
run_mutant D1 "unreadable \\(d\\): doctor: the ownership line doesn't say what it couldn't check"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(name, loaded.config, configPath, paths, { kind: "provider", id: info.providerId }, { address: enterpriseAddress, requireBound: false });' 'readProviderSecret(name, loaded.config, configPath, paths, { kind: "provider", id: name.replace(/\..*$/, "") }, { address: enterpriseAddress, requireBound: false });'
run_mutant E1 "registration: enterprise-openai with its key from enterprise-azure.secret \(models\) was not refused with 422"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: providerId }, { address: providerSendAddress(agentDir, providerId), requireBound: false });' 'readProviderSecret(secret, loaded.config, configPath, paths, { kind: "provider", id: secret.replace(/^provider-|\.key$/g, "") }, { address: providerSendAddress(agentDir, providerId), requireBound: false });'
run_mutant H1 "hosted: anthropic with provider-openai.key was not refused with 422 and the rule"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "mcp", id: serverId }, { address: address.toString(), requireBound: false });' 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "provider", id: "openai" }, { address: address.toString(), requireBound: false });'
run_mutant M1 "MCP: server other with provider-openai.key was not refused with 422, the rule and the fix"

mutate "${GATEWAY_INDEX}" '        if (webSecret && ownerRefusal) {' '        if (webSecret && ownerRefusal && webSecret === "-") {'
run_mutant W1 "web search: the key set to provider-openai.key was not refused with 422 and the rule"

mutate "${PI_RESOLVER}" 'export const configValuePolicySeesLiterals = true;' 'export const configValuePolicySeesLiterals = false;'
run_mutant P1 "own local-openai \(local-openai.key\): Test failed" pi

mutate "${SMOKE}" '  if (direct.has(name)) continue;' '  if (direct.has(name) || name.length > 0) continue;'
run_mutant G1 "own local-openai \(local-openai.key\): registration refused" smoke

mutate "${EMBEDDING}" '    const unavailable = "error" in endpoint ? endpoint.error : ownerRefusal;' '    const unavailable = "error" in endpoint ? endpoint.error : (ownerRefusal ?? undefined) && undefined;'
# The outbound guard holds when this check is gone: the doctor's sample request is refused at the network instead.
run_mutant X1 "enterprise-openai: embedding: the doctor's sample request doesn't give the rule and the secret" source "enterprise-openai: embedding: the endpoint was asked"

mutate "${GATEWAY_INDEX}" '    if (storedSecretNameExact(paths.dataDir, name) && lstatSync(secretPath).isFile())' '    if ((storedSecretNameExact(paths.dataDir, name) || name.length > 0) && lstatSync(secretPath).isFile())'
# Killed on every filesystem by the unlistable-folder case (on a case-insensitive one the mixed-case case fails too).
run_mutant Y1 "exact name: with the secrets folder unlistable, mcp-docs.token was read without its name being confirmed"

# Each route's own check of the name, one at a time: a folded name taken as one nothing is stored under.
mutate "${GATEWAY_INDEX}" '      const writeNameState = storedSecretNameState(paths.dataDir, name);' '      const writeNameState = [storedSecretNameState(paths.dataDir, name)].map((state) => (state === "folded" ? "missing" : state) as typeof state)[0]!;'
run_mutant Y2 "twin: storing mcp-twin.token was not refused with 409" source "" "twin: MCP-Twin.token no longer holds the value stored under its own name
twin: a record was written for mcp-twin.token, a name no file is stored under
twin: MCP server twin-other sent the value stored as mcp-twin.token" folding
mutate "${GATEWAY_INDEX}" '      const deleteNameState = storedSecretNameState(paths.dataDir, name);' '      const deleteNameState = [storedSecretNameState(paths.dataDir, name)].map((state) => (state === "folded" ? "missing" : state) as typeof state)[0]!;'
run_mutant Y6 "twin: DELETE mcp-twin.token was not refused with 409" source "" "twin: DELETE mcp-twin.token removed MCP-Twin.token's file" folding
mutate "${CORE_OWNERS}" '    lstatSync(join(dir, name));
    return "folded";' '    lstatSync(join(dir, name));
    return "missing";'
run_mutant Y3 "FAIL unit: FAIL\\[twin state mcp-twin.token\\]" source "" "twin: storing mcp-twin.token was not refused with 409" folding
mutate "${CORE_OWNERS}" '  if (unconfirmed !== undefined) return' '  if (unconfirmed !== undefined && where === "-") return'
run_mutant Y4 "FAIL unit: FAIL\\[twin connector unlisted\\]" source "" "with the folder unlistable, Telegram's own check didn't refuse the hosted key"
mutate "${CORE_OWNERS}" '    if (storedSecretNameState(options.dataDir, name) !== "exact") return;' '    if (storedSecretNameState(options.dataDir, name) !== "exact" && name === "-") return;'
run_mutant Y5 "FAIL unit: FAIL\\[twin upgrade bind\\]"
mutate "${GATEWAY_INDEX}" '(webSecretExact ? bindForRegistration(' '(webSecretExact || webSecret.length > 0 ? bindForRegistration('
run_mutant Y7 "twin: the web search setting bound ws-gone.secret, which no file is stored under"
# A name that can't be confirmed (the folder can't be listed or searched), on every disk.
mutate "${GATEWAY_INDEX}" '      if (writeNameState === "folded" || writeNameState === "unlisted") {' '      if (writeNameState === "folded") {'
run_mutant PU1 "twin: with the secrets folder unlistable, storing unl-new.secret was not refused with 409" source "" "twin: with the secrets folder unlistable, unl-new.secret was written
twin: with the secrets folder unlistable, a record was written for unl-new.secret"
mutate "${GATEWAY_INDEX}" '      if (deleteNameState === "folded" || deleteNameState === "unlisted") {' '      if (deleteNameState === "folded") {'
run_mutant PU2 "twin: with the secrets folder unlistable, DELETE unl-held.secret was not refused with 409" source "" "twin: with the secrets folder unlistable, DELETE unl-held.secret removed its file"
mutate "${CORE_OWNERS}" '    // Only "no such entry" is missing; any other answer can'"'"'t rule out a folded name.
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unlisted";' '    // Only "no such entry" is missing; any other answer can'"'"'t rule out a folded name.
    void error;
    return "missing";'
run_mutant PU3 "FAIL unit: FAIL\\[twin state unsearchable folder\\]"
mutate "${CORE_OWNERS}" '    const like = name.normalize("NFKC").toLowerCase().replace(/ß/g, "ss");' '    const like = name.toLowerCase().replace(/ß/g, "ss");'
run_mutant N3 "FAIL unit: FAIL\\[twin doctor web-[^]]+earch-brave\\]" source "" "" folding
mutate "${CORE_OWNERS}" '...(index.folderUnreadable && sorted[0]!.endsWith(UNCONFIRMED_NAME_SUFFIX) ? { unconfirmedIn' '...(sorted[0]!.endsWith(UNCONFIRMED_NAME_SUFFIX) ? { unconfirmedIn'
run_mutant UB "FAIL unit: FAIL\\[host-made label in a listable folder\\]"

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

mutate "${GATEWAY_INDEX}" '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "mcp", id: serverId }, { address: url, requireBound: true });' '    const read = readProviderSecret(name, loaded.config, configPath, paths, storedSecretOwner(paths.dataDir, name) ?? { kind: "mcp", id: serverId }, { address: url, requireBound: true });'
run_mutant RA "MCP call: hand's reader returned another owner's secret"

mutate "${DOCTOR}" '      if (refusal) check(checks, "fail", lineId(`mcp.secretOwner.' '      if (refusal && server.id === "-") check(checks, "fail", lineId(`mcp.secretOwner.'
run_mutant RB "doctor: no mcp.secretOwner.hand line"

mutate "${GATEWAY_INDEX}" '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "web-search" }, { address: WEB_SEARCH_KEY_ADDRESS, requireBound: true });' '    const read = readProviderSecret(name, loaded.config, configPath, paths, storedSecretOwner(paths.dataDir, name) ?? { kind: "web-search" }, { address: WEB_SEARCH_KEY_ADDRESS, requireBound: true });'
run_mutant RC "web search: the reader returned another owner's secret"
mutate "${GATEWAY_INDEX}" 'probeWebSearch(gateConfig.config, webSearchKeyReader(paths))' 'probeWebSearch(gateConfig.config, (name: string) => ({ value: readFileSync(join(paths.dataDir, "secrets", name), "utf8").trim() }))'
run_mutant RP "doctor: the web search probe wasn't refused with the rule"

mutate "${CORE_OWNERS}" '  if (!bound && !options.requireBound) return undefined;' '  if (!options.requireBound) return undefined;'
run_mutant BR "bind: local-openai re-pointed to another address was not refused with the rule and the fix"

mutate "${CORE_PROBE}" '    const copy = crossOwnerSecretCopy(dataDir, user, value, [], { address: params.baseUrl, allowUnbound: true });' '    const copy = crossOwnerSecretCopy(dataDir, user, value, []);'
run_mutant BP "bind: probe: local-openai's own key at another address: the listing sent Authorization"

mutate "${GATEWAY_POLICY}" '  if (entry) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(entry)), user, entry.copy);' '  if (entry && !entry.copy.addressMismatch) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(entry)), user, entry.copy);'
run_mutant BT "bind: \[a stored env value bound to another address\] enterprise-bedrock: Test: it was not refused"

mutate "${GATEWAY_POLICY}" ', hostCredentialFiles(config, configPath), { address: providerSendAddresses(agentDir, providerId) });' ', hostCredentialFiles(config, configPath));'
run_mutant BS "bind: sink: local-openai's own literal at another address: the resolver resolved it"

mutate "${EMBEDDING}" '  if (copy) return crossOwnerCopyMessage(' '  if (copy && !copy.copy.addressMismatch) return crossOwnerCopyMessage('
run_mutant BE "bind: enterprise-openai: embedding: the doctor's sample request doesn't say the key was entered for another address" source "bind: enterprise-openai: embedding: the endpoint was asked at another address"

mutate "${DOCTOR}" '    for (const entry of found.entries) {' '    for (const entry of found.entries.filter((item) => !item.copy.addressMismatch)) {'
run_mutant BD "bind: \[a key bound to another address\] local-openai: doctor: no line names the entry"

mutate "${CORE_OWNERS}" '    if (binding.allowUnbound && owned.some((name) => !read.records.get(name)?.address)) return undefined;' '    if (owned.some((name) => !read.records.get(name)?.address)) return undefined;'
run_mutant BU "bind: \[a key stored after the upgrade and never registered\] ollama-cloud: sink: the provider is offered as available" source "ollama-cloud: (the other address got|the stub got)"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "mcp", id: serverId }, { address: address.toString(), requireBound: false });' 'readProviderSecret(body.secret, loaded.config, configPath, paths, { kind: "mcp", id: serverId });'
mutate "${GATEWAY_INDEX}" '          const bindRefusal = typeof body.secret === "string" ? bindForRegistration(paths.dataDir, body.secret, { kind: "mcp", id: serverId }, address.toString()) : undefined;' '          const bindRefusal = typeof body.secret === "string" && serverId === "-" ? bindForRegistration(paths.dataDir, body.secret, { kind: "mcp", id: serverId }, address.toString()) : undefined;'
run_mutant BMS "bind: MCP server docs re-pointed to another address was not refused with 422"

mutate "${GATEWAY_INDEX}" 'readProviderSecret(server.secret, loaded.config, configPath, paths, { kind: "mcp", id: server.id }, { address: server.url, requireBound: true });' 'readProviderSecret(server.secret, loaded.config, configPath, paths, { kind: "mcp", id: server.id });'
run_mutant BMD "bind: discover: the refusal doesn't say the token was entered for another address" source "bind: discover: MCP server docs at another address was asked"

mutate "${GATEWAY_INDEX}" '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "mcp", id: serverId }, { address: url, requireBound: true });' '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "mcp", id: serverId });'
run_mutant BMC "bind: MCP call: docs's token read for another address"

mutate "${GATEWAY_INDEX}" '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "web-search" }, { address: WEB_SEARCH_KEY_ADDRESS, requireBound: true });' '    const read = readProviderSecret(name, loaded.config, configPath, paths, { kind: "web-search" });'
run_mutant BW "bind: web search: the key was read although it was entered for another address"

mutate "${GATEWAY_INDEX}" 'error: keyRefusalText(result.error, 1500) ?? maskInlineSecrets(result.error).slice(0, 500) });' 'error: keyRefusalText(result.error, 1500) ?? maskInlineSecrets(result.error).slice(0, 1500) });'
mutate "${GATEWAY_INDEX}" 'keyRefusalText(detail, 1500) ?? detail.slice(0, 400)' 'keyRefusalText(detail, 1500) ?? detail.slice(0, 1500)'
mutate "${GATEWAY_INDEX}" 'keyRefusalText(error.message, 1520) ?? maskInlineSecrets(error.message).slice(0, 520)' 'keyRefusalText(error.message, 1520) ?? maskInlineSecrets(error.message).slice(0, 1520)'
run_mutant K1 "error text: the Test shows [0-9]+ characters of the provider's answer, past the old bound"

mutate "${PI_PROVIDER}" '        availableModelCount: refusal ? 0 : available.filter((model) => model.provider === provider).length,' '        availableModelCount: available.filter((model) => model.provider === provider).length,'
run_mutant A1 "\[auth.json env copy of a connector token\] enterprise-bedrock: sink: the provider is offered as available"

mutate "${CORE_OWNERS}" '  return serviceAccount && serviceAccount !== value ? [value, serviceAccount] : [value];' '  return serviceAccount && serviceAccount === value ? [value, serviceAccount] : [value];'
run_mutant V1 "\[a Vertex service account key copy\] enterprise-vertex: doctor: no line names the entry"

mutate "${CREDENTIALS}" '    if (refusal) return { present: false, error: refusal };' '    if (refusal && path === "-") return { present: false, error: refusal };'
# CR, CI and BU: the outbound guard holds when the check is gone (nothing reaches the stub); the check's own text is gone.
run_mutant CR "connectors: Telegram's status doesn't say whose secret it named" source "connectors: Telegram on provider-openai.key: the stub got"
mutate "${CORE_OWNERS}" '      if (entry.dev === target.dev && entry.ino === target.ino) names.push(name);' '      if (join(dir, name) === path) names.push(name);'
run_mutant CI "doctor: no connector.secretOwner.telegram.tokenFile line for the link to the hosted key" source "connectors: Telegram through a link to provider-openai.key: the stub got"
mutate "${SYNAPSE}" '  if (refusal) return { ok: false, error: refusal };' '  if (refusal && tokenFile === "-") return { ok: false, error: refusal };'
run_mutant CS "connectors: Synapse's status doesn't say its token was entered for another address" source "connectors: Synapse at another address: the stub got"
mutate "${SYNAPSE}" 'baseUrl === undefined ? {} : { address: baseUrl }' '{}'
# The outbound guard holds when this check is gone: nothing reaches the other address.
run_mutant CA "connectors: Synapse's status doesn't say its token was entered for another address" source "connectors: Synapse at another address: the stub got"
mutate "${GATEWAY_INDEX}" '    for (const name of names) bindSecretAddress(paths.dataDir, name, baseUrl, "registration");' '    for (const name of names.filter(() => false)) bindSecretAddress(paths.dataDir, name, baseUrl, "registration");'
run_mutant CB "connectors: Synapse's token entered again was not sent to its new address"
mutate "${CORE_OWNERS}" '        if (owner === undefined && !ownedElsewhere && !bound.some((entry) => entry.name === name)) {' '        if (owner === undefined && !ownedElsewhere && name === "-" && !bound.some((entry) => entry.name === name)) {'
run_mutant CU "adoption: synapse.token wasn't adopted by connector synapse"
mutate "${DOCTOR}" '        if (refusal) check(checks, "fail", lineId(`connector.secretOwner.' '        if (refusal && connectorId === "-") check(checks, "fail", lineId(`connector.secretOwner.'
run_mutant CD "doctor: no connector.secretOwner.telegram.tokenFile line"
mutate "${CORE_OWNERS}" '  for (const model of Array.isArray(provider?.models) ? provider!.models : []) {' '  for (const model of [] as NonNullable<ProviderEntryForAddress["models"]>) {'
run_mutant MB1 "bind: \\[a model-level baseUrl at another address\\] enterprise-openai: the provider is offered as available" source "bind: \\[a model-level baseUrl at another address\\] enterprise-openai: the other address got"
mutate "${CORE_OWNERS}" '  if (api === "azure-openai-responses") {' '  if (api === "azure-openai-responses" || typeof env?.AZURE_OPENAI_BASE_URL === "string") {'
run_mutant MB2 "bind: \\[an Azure base URL on a provider whose API is not Azure\\] local-openai: the provider is offered as available" source "bind: \\[an Azure base URL on a provider whose API is not Azure\\] local-openai: the other address got"
mutate "${CORE_OWNERS}" '  } else if (api === "google-vertex") {' '  } else if (api === "google-vertex" || (typeof baseUrl === "string" && baseUrl.includes("{location}"))) {'
run_mutant MB3 "bind: \\[a \\{location\\} template on another API\\] enterprise-vertex: the provider is offered as available" source "bind: \\[a \\{location\\} template on another API\\] enterprise-vertex: the other address got"
mutate "${CORE_OWNERS}" '      return `${url.protocol}//${host}:${port}`.slice(0, 300);' '      return `${url.protocol}//${host}`.slice(0, 300);'
run_mutant RV1 "bind: local-openai at another port on the same host was not refused with 422"
mutate "${CORE_OWNERS}" '    owners[name] = { ...(kept ? { owner: kept } : {}), storedAt: new Date().toISOString() };' '    owners[name] = { ...owners[name], ...(kept ? { owner: kept } : {}), storedAt: new Date().toISOString() };'
run_mutant RV4 "bind: local-openai.key stored again was not taken at another address"
mutate "${CORE_OWNERS}" '    const owned = [...holders].filter((name) => sameSecretOwner(storedSecretOwner(options.dataDir, name, ownersOf(read.records)), user)).sort();' '    const owned = [...holders].sort();'
run_mutant RV5 "upgrade: provider-openai.key, which local-openai doesn't own, was bound by the upgrade step"
mutate "${GATEWAY_POLICY}" '  return (text.length <= refusal.length + 64 ? text : refusal).slice(0, max);' '  return text.slice(0, max);'
run_mutant RV6 "FAIL\\[refusal alone\\]"
mutate "${SHOWN}" '  return printable.length > max ? `${printable.slice(0, max)}...` : printable;' '  return printable;'
run_mutant RV7 "error text: lmstudio: the Test's refusal doesn't end with the whole fix"
mutate "${GATEWAY_INDEX}" '    const preBound = parsed.secret ? await bindBeforeSending(' '    const preBound = parsed.secret && parsed.secret === "-" ? await bindBeforeSending('
# With the outbound guard, a listing sent before its key is bound is refused at the network, so the registration fails.
run_mutant RX "own local-openai \(local-openai.key\): registration refused"
mutate "${CORE_OWNERS}" '    if (current.boundAt !== boundAt) return;' '    if (current.boundAt !== boundAt && name === "-") return;'
run_mutant RX2 "race: a registration that failed took back the binding a completed one uses"
mutate "${GATEWAY_INDEX}" '        await withAdminWriteLock(() => unbindRegistration(paths.dataDir, boundHere, parsed.baseUrl));' '        await withAdminWriteLock(() => boundHere.length < 0 && unbindRegistration(paths.dataDir, boundHere, parsed.baseUrl));'
run_mutant RM3 "race: a failed registration left its binding \\(lmstudio\\)"
mutate "${GATEWAY_INDEX}" '        await withAdminWriteLock(() => unbindRegistration(paths.dataDir, boundHere, enterpriseAddress));' '        await withAdminWriteLock(() => boundHere.length < 0 && unbindRegistration(paths.dataDir, boundHere, enterpriseAddress));'
run_mutant RM4 "race: a failed registration left its binding \\(enterprise-openai\\)"
mutate "${CORE_OWNERS}" '  for (const name of names) {
    const owner = storedSecretOwner(dataDir, name, owners);' '  for (const name of names.slice(-1)) {
    const owner = storedSecretOwner(dataDir, name, owners);'
run_mutant RM1 "Telegram's own check didn't refuse a file whose other name is the hosted key"
mutate "${CORE_OWNERS}" '    if (resource) return normalizeSecretAddress(' '    if (resource && resource.length < 0) return normalizeSecretAddress('
run_mutant RM5 "bind: \\[an Azure resource name in the env\\] local-openai: the provider is offered as available"
mutate "${CORE_OWNERS}" '    if (base && !endpointRegion) return normalizeSecretAddress(base);' '    if (base) return normalizeSecretAddress(base);'
run_mutant RM6 "bind: \\[a Bedrock region in the env other than the host\\] enterprise-bedrock: the provider is offered as available"
mutate "${GATEWAY_INDEX}" '      if (sendAddresses.length !== 1) {' '      if (sendAddresses.length < 0) {'
run_mutant RM8 "bind: a hosted provider sending to more than one address: setting its key answered"
mutate "${DOCTOR}" '        if (!/File$/.test(setting) || typeof value' '        if (setting !== "tokenFile" || typeof value'
run_mutant RM11 "doctor: no connector.secretOwner.slack.appTokenFile line"
mutate "${CORE_OWNERS}" '    return dirname(real) === folder ? [basename(real)] : [];' '    return real === folder ? [basename(real)] : [];'
run_mutant RN1 "with the folder unlistable, Telegram's own check didn't refuse the hosted key"
mutate "${CORE_OWNERS}" '        if (owner === undefined && !ownedElsewhere && !bound.some((entry) => entry.name === name)) {' '        if (owner === undefined && (ownedElsewhere || !ownedElsewhere) && !bound.some((entry) => entry.name === name)) {'
run_mutant RN2 "adoption: an alias of a file with an owner was adopted"
mutate "${GATEWAY_INDEX}" '  installEgressGuard();' '  void installEgressGuard;'
mutate "${REDIRECT_GUARD}" '  installEgressGuard();' '  void installEgressGuard;'
run_mutant EG "sink: \\[Pi sends elsewhere\\] local-openai: (the turn didn't fail|the other address got)"
mutate "${PI_PROVIDER}" ' : sinkRefusalFor(`provider:${provider}`);' ' : sinkRefusalFor(`provider:${provider}`) && undefined;'
run_mutant SR "sink: \\[Pi sends elsewhere\\] local-openai: /admin/models doesn't show the guard's refusal after the turn"
mutate "${KEY_SOURCES}" '      if (credential?.type !== "oauth") continue;' '      if (credential?.type !== "oauth" || providerId.length > 0) continue;'
run_mutant MO1 "sink: \\[a Radius sign-in\\] radius: the provider is offered as available" source "the other address got|network guard refused"
mutate "${CORE_OWNERS}" '  if (usesBedrock && proxyInEnv) addresses.add(' '  if (usesBedrock && proxyInEnv && providerId === "-") addresses.add('
run_mutant MB4 "sink: \\[a Bedrock proxy in the provider's env\\] enterprise-bedrock: the provider is offered as available" source "the other address got|network guard refused"

mutate "${EGRESS_GUARD}" '  const index = storedSecretValueIndex(dataDir, skippedFiles());' '  const index = storedSecretValueIndex(dataDir, skippedFiles());
  if (index.unreadable.length || index.folderUnreadable) return { error: "the stored secrets can'"'"'t all be read" };'
run_mutant UG "unreadable \\(a\\): another provider's Test failed"
mutate "${CORE_OWNERS}" '    return mine.length ? { error: unreadableOwnText(mine[0]!, user) } : undefined;' '    return index.unreadable.length ? { error: unreadableOwnText(index.unreadable[0]!, user) } : undefined;'
run_mutant UC "unreadable \\(a\\): another provider's Test failed"
mutate "${CORE_OWNERS}" '    return mine.length ? { error: unreadableOwnText(mine[0]!, user) } : undefined;' '    return undefined;'
run_mutant UN "unreadable \\(a\\): Test: the provider that uses unreadable.secret was not refused with its name"
mutate "${CORE_OWNERS}" '      addValues(names, file.name, valuesRead.get(file.path)?.values ?? []);' '      addValues(names, file.name, []);'
run_mutant UK "unreadable \\(b\\): a copy of mcp-docs.token's value was not refused by that secret's name"
mutate "${CORE_OWNERS}" '        else addValues(names, entry.name, entry.values);' '        else void entry;'
run_mutant UF "unlistable \\(c\\): a copy of mcp-docs.token's value was not refused by that secret's name"
mutate "${DOCTOR}" '      for (const name of index.unreadable) {' '      for (const name of index.unreadable.filter(() => false)) {'
run_mutant UD "unreadable \\(d\\): doctor: no failing line names unreadable.secret"
mutate "${DOCTOR}" '      if (index.folderUnreadable) {' '      if (index.folderUnreadable && paths.dataDir === "-") {'
run_mutant UL "unlistable \\(d\\): doctor: no failing line names the folder"

if anchors_only; then anchors_finish stored-secret-owner "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" -gt 0 && $((killed + notrun)) == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants killed, ${notrun} not run" >&2; exit 1; }
if [[ "${notrun}" -gt 0 ]]; then
  echo "== Stored secret ownership mutation check passed: ${killed} of ${TOTAL} mutants killed; ${notrun} NOT RUN (this filesystem doesn't fold names) =="
else
  echo "== Stored secret ownership mutation check passed: ${killed} of ${TOTAL} mutants killed =="
fi
