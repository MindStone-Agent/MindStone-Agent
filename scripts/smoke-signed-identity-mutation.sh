#!/usr/bin/env bash
# Mutation check for smoke:signed-identity (#394): each mutant breaks one check or refusal, and the smoke must fail on it
# with the named assertion. A mutant that doesn't build, doesn't reach the built files, or crashes the run (the smoke
# doesn't reach its last line, or the gateway stops answering the bare token's control turn) is an error here, never a
# kill. Run it alone: it rewrites source files for a moment and puts every one back (checked by checksum) when it ends,
# however it ends. ONLY=<regex of mutant ids> runs just those. A mutant marked "module" runs the module checks only (they cover it); the rest run the whole smoke.
# A mutant marked "smoke" is in the smoke itself: nothing built changes, so it must change the smoke and still parse.
# A mutant that changes the signed message on the gateway's side alone (M2-M6, M9, M20, M24) is killed by the vectors:
# the message must be the contract's byte for byte. The whole smoke fails on those too (every signed control turn is
# refused), but that is not the named kill.
#   M1 verification always succeeds                     M2-M6 the message drops the user id, role, conversation, model, ts
#   M7 future skew unchecked                            M8 the past window unchecked
#   M9 method and target dropped                        M10 the body isn't read before verifying (signed as none)
#   M11 a missing signature falls through to the claim  M12 a missing signature falls back to the install caller
#   M13 scope not checked                               M17 any key id verifies with a configured key
#   M18 the key setting's host-only rule removed        M19 the model rule removed
#   M20 history and parent id dropped from the message  M21 the User-session check removed
#   M22 owner metadata kept on signed requests          M23 the title/summary exception by model text
#   M24 null and "" sign the same                       M25 a null model accepted on a turn
#   M26 the nonce set removed                           M27 the restart rule removed
#   M28 enforcement read from the key alone             M29 the User-session check on the decoded key text
#   M30 a full nonce set accepts                        M31 no pre-read cap (no 413)
#   M32 the doctor's flag-on-no-key line removed        M33 the start log line removed
#   M34 /admin/status never reports verification        M35 session lists not filtered
#   M36 WebSocket upgrades not checked                  M37 config validation lets the default session be a User's
#   M38 config validation skips the key setting         M39 a third key no longer verifies nothing
#   M40-M49 one site's User-session check removed (chat turn, REST runs, RPC history/inject/send/abort, HTTP
#           history/send/abort/inject)
#   M50 the check after the service token removed       M51, M52 a route reads the stream, not the checked body
#   M53 refusals not logged                             M54 the refusal log names the user id
#   M55-M58 header strictness: model spelling, signature spelling, nonce on chat, model on request
#   M59 signed values the gateway would change are accepted; M60-M62 one part of that rule removed (NFKC, trim, the
#       whitespace, control and format characters)
#   M63 enforcement from a key list only (a string or misspelled setting turns it off)   M64 a stored default session
#       naming a User's conversation used at run time   M65 the doctor doesn't name it   M66 a model-rule refusal not
#       logged   M67 a signed user id without a role accepted   M68 only the user id and role make a request
#       identity-bearing   M69 request scope accepted on the turn routes   M70 the sweep drops every nonce   M71 a nonce
#       held only to ts+1   M72 a malformed % in a session key not refused   M73 the restart rule one second short
#       M74 the past window one second short   M75 the doctor and lockout read the key list only   M76 a refusal's text
#       says the install has no key   M77 a sender past the body limit can hold the connection open
#   M78 a private key shown by the config view   M79 the doctor silent on a stored non-public-key entry   M80 a null
#       key setting leaves enforcement off   M81 no doctor warning for a misnamed block   M82 the Pi adapter reads the
#       stored default session around the rule   M83 GET /admin/config doesn't list the key ids   M84 the doctor silent on
#       a private key elsewhere in the key block   M85 the misnamed-block warning misses a name that starts with "console"
#   M87 the doctor's identity check dropped (#713)  M88 the doctor exits 0 on a failed check (#713)
#   M89 the start's wait counts from the launch again (#713, smoke)
#   M90 the identity check's 413 for a signed body over 12 MiB not logged (#770)
#   M91 that 413's line shows the body's first bytes  M92 that 413's line shows the request's signature (#770)
#   UM14 forwardedUserOf reads raw headers              UM14b roleHeaderSentOf reads the raw header
#   UM15 the admin gate reads the raw role header       UM16 usage attribution reads raw headers
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-signed-identity-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

MODULE="packages/mindstone-gateway/src/identity-signature.ts"
GATEWAY="packages/mindstone-gateway/src/index.ts"
ADMIN_API="packages/mindstone-gateway/src/admin-api.ts"
CORE_IDENTITY="packages/mindstone-core/src/security/console-identity.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
VALIDATION="packages/mindstone-core/src/wizard/config.ts"
CLI="packages/mindstone-cli/src/index.ts"
SMOKE="scripts/smoke-signed-identity.sh"
FILES=("${MODULE}" "${GATEWAY}" "${ADMIN_API}" "${CORE_IDENTITY}" "${DOCTOR}" "${VALIDATION}" "${CLI}" "${SMOKE}" "packages/mindstone-core/src/routing/session.ts" "packages/mindstone-pi-adapter/src/index.ts")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced, so a restored file's built output is always the source's.
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { find packages/*/dist -name '*.js' -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
# The run's status survives the cleanup, and a run that stops before its last line (an unbound variable, say, which
# bash 3.2 reports to an EXIT trap as status 0) fails: only reaching the end sets `completed`.
completed=""
cleanup() {
  local status=$?
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sum)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built files differ from the clean build after the run" >&2; exit 1; fi
  rm -rf "${BACKUP}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the mutation check stopped before its end" >&2; status=1; fi
  exit "${status}"
}
if anchors_only; then trap 'rm -rf "${BACKUP}"' EXIT; else trap cleanup EXIT; fi
# MUTATION_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if ! anchors_only && [[ "${MUTATION_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${MUTATION_SELFTEST_NOT_SET}"; fi

# Replace the Nth (default: the only) occurrence of $2 with $3 in $1; an error when it isn't there exactly as asked.
mutate() {
  FILE="$1" OLD="$2" NEW="$3" NTH="${4:-0}" python3 - <<'PY'
import os, sys
path, old, new, nth = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"], int(os.environ["NTH"])
text = open(path).read()
count = text.count(old)
if nth == 0:
    if count != 1:
        sys.exit(f"mutation anchor found {count} times in {path}: {old!r}")
    open(path, "w").write(text.replace(old, new))
else:
    if count < nth:
        sys.exit(f"mutation anchor found {count} times in {path}, wanted occurrence {nth}: {old!r}")
    at = -1
    for _ in range(nth):
        at = text.index(old, at + 1)
    open(path, "w").write(text[:at] + new + text[at + len(old):])
PY
}

echo "== Signed forwarded identity mutation check =="
bash -n scripts/smoke-signed-identity.sh
node --check scripts/smoke-signed-identity-checks.mjs
node --check scripts/lib/sign-identity.mjs
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
anchors_only || echo "-- unmutated: the smoke passes"
anchors_only || SKIP_BUILD=1 ./scripts/smoke-signed-identity.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed=0
killed_ids=()
run_mutant() {
  local id="$1" expected="$2" scope="${3:-full}"
  # ONLY=<regex of ids> runs just those (while fixing one); the evidence is a run without it.
  if [[ -n "${ONLY:-}" ]] && ! grep -Eq "^(${ONLY})$" <<<"${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  if [[ "${scope}" == "smoke" ]]; then
    bash -n "${SMOKE}" || { echo "ERROR ${id}: the smoke does not parse" >&2; exit 1; }
    ! cmp -s "${SMOKE}" "${BACKUP}/${SMOKE}" || { echo "ERROR ${id}: the mutant did not change the smoke" >&2; exit 1; }
  else
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  fi
  local out status=0
  if [[ "${scope}" == "module" ]]; then
    out="$(SKIP_BUILD=1 SMOKE_MODULE_ONLY=1 ./scripts/smoke-signed-identity.sh 2>&1)" || status=$?
  else
    out="$(SKIP_BUILD=1 ./scripts/smoke-signed-identity.sh 2>&1)" || status=$?
  fi
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  # A crash is not a kill: the run must reach its last line, and (whole smoke) the gateway must still serve the control.
  grep -q "^Signed forwarded identity smoke test: " <<<"${out}" || { echo "ERROR ${id}: the smoke did not run to its end (a crash, not a kill)" >&2; tail -n 20 <<<"${out}" >&2; exit 1; }
  grep -q "^signed identity module checks: " <<<"${out}" || { echo "ERROR ${id}: the module checks did not run to their end" >&2; exit 1; }
  if [[ "${scope}" != "module" ]]; then
    grep -q "^ok 7 the bare token: the Admin agent answers" <<<"${out}" || { echo "ERROR ${id}: the gateway's control turn failed (a broken gateway, not a kill)" >&2; grep -E "^FAIL" <<<"${out}" | head -5 >&2; exit 1; }
  fi
  # Several assertions, joined with " && ", must each fail.
  local pattern rest="${expected}"
  while [[ -n "${rest}" ]]; do
    pattern="${rest%% && *}"
    if [[ "${rest}" == *" && "* ]]; then rest="${rest#* && }"; else rest=""; fi
    if ! grep -Eq "^FAIL ${pattern}" <<<"${out}"; then
      echo "SURVIVED ${id}: the smoke failed, but not with the expected assertion /^FAIL ${pattern}/" >&2
      grep -E "^FAIL" <<<"${out}" | head -20 >&2
      exit 1
    fi
  done
  echo "killed ${id}: $(grep -Em1 "^FAIL ${expected%% && *}" <<<"${out}" | cut -c1-160)"
  killed=$((killed + 1))
  killed_ids+=("${id}")
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}
if anchors_only; then
  # mutate's 4th argument, N, names the Nth occurrence; none (0) means exactly once, as the real mutate does. The 5th,
  # T, is how many times OLD is in the file (the real mutate ignores it): anchors-only mode wants exactly T, so a new
  # copy of OLD that would move the Nth is stale.
  mutate() { if [[ "${4:-0}" == 0 ]]; then anchors_edit "$1" "$2" "$3"; else anchors_edit "$1" "$2" "$3" "nth:$4${5:+:$5}"; fi; }
  run_mutant() { anchors_mutant "$1"; }
fi

# --- The signature and the message
mutate "${MODULE}" '  if (!verified) return { ok: false, code: "identity_signature_invalid" };
' ''
run_mutant M1 "3 tampered userId: 401"
for spec in "M2|x-mindstone-user-id" "M3|x-mindstone-user-role" "M4|x-mindstone-conversation-id"; do
  IFS='|' read -r mid header <<<"${spec}"
  mutate "${MODULE}" '...FORWARDED_IDENTITY_HEADERS.map((name) => fields.headers[name]),' "...FORWARDED_IDENTITY_HEADERS.map((name) => (name === \"${header}\" ? null : fields.headers[name])),"
  run_mutant "${mid}" "V1 chat-admin-turn message" module
done
mutate "${MODULE}" '    fields.model,
    ...FORWARDED_IDENTITY_HEADERS' '    null,
    ...FORWARDED_IDENTITY_HEADERS'
run_mutant M5 "V1 chat-admin-turn message" module
mutate "${MODULE}" '    fields.ts,
' '    0,
'
run_mutant M6 "V1 chat-admin-turn message" module
mutate "${MODULE}" ' || parsed.ts > input.now + window.ahead)' ')'
run_mutant M7 "3 future-skewed: 401"
mutate "${MODULE}" 'if (parsed.ts < input.now - window.back || ' 'if ('
run_mutant M8 "3 expired: 401"
mutate "${MODULE}" '    method: request ? input.method : null,
    target: request ? input.target : null,' '    method: null,
    target: null,'
run_mutant M9 "V1 request-admin-status verifies" module
mutate "${MODULE}" 'if (parsed.scope === "request" && readBody) {' 'if (parsed.scope === "request" && !readBody) {'
run_mutant M10 "B1 a signature with no body refuses a request with one" module
mutate "${MODULE}" '    if (!signatureSent) return refuse("identity_signature_required");' '    if (!signatureSent) { recordForwardedIdentity(req, { state: "unsigned", headers, signatureSent }); return undefined; }'
run_mutant M11 "2 unsigned claim on chat: 401"
mutate "${MODULE}" '    if (!signatureSent) return refuse("identity_signature_required");' '    if (!signatureSent) { recordForwardedIdentity(req, NO_IDENTITY); return undefined; }'
run_mutant M12 "15 an unsigned role admin claim: 401"
mutate "${MODULE}" '    if (!scopes[parsed.scope]) return refuse("identity_signature_scope", parsed.kid);' ''
run_mutant M13 "5 a chat signature on /admin/status: 403"
mutate "${MODULE}" 'const key = input.keys.get(parsed.kid);' 'const key = input.keys.get(parsed.kid) ?? [...input.keys.values()][0];'
run_mutant M17 "K1 a configured key's signature under an unknown key id refused" module
mutate "${GATEWAY}" '/^gateway\.(auth|admin|consoleIdentity)(\.|$)/,' '/^gateway\.(auth|admin)(\.|$)/,'
run_mutant M18 "9 an admin write adding a public key: 422 && 9 an admin write removing the keys: 422"
mutate "${GATEWAY}" '  if (!signedModelAllowed(identity, input.model, isTitleRequest(config, input.model) || isSummaryRequest(config, input.model))) {' '  if (!signedModelAllowed(identity, input.model, true)) {'
run_mutant M19 "3 tampered model: 401"
mutate "${MODULE}" '...FORWARDED_IDENTITY_HEADERS.map((name) => fields.headers[name]),' '...FORWARDED_IDENTITY_HEADERS.map((name) => (name === "x-mindstone-history" || name === "x-mindstone-parent-message-id" ? null : fields.headers[name])),'
run_mutant M20 "V1 chat-admin-turn message" module
mutate "${GATEWAY}" '  return consoleIdentityEnforced(config) && sessionKeys.some((key) => namesUserConsoleSession(key));' '  return false;'
run_mutant M21 "12 HTTP history \(key\): 403"
mutate "${GATEWAY}" 'const metadata0 = audience === "owner" && identity.state !== "signed"' 'const metadata0 = audience === "owner"'
run_mutant M22 "3b metadata can't move an Admin's signed turn"
mutate "${GATEWAY}" 'signedModelAllowed(identity, input.model, isTitleRequest(config, input.model) || isSummaryRequest(config, input.model))' 'signedModelAllowed(identity, input.model, input.model === "mindstone/title" || input.model === "mindstone/summary")'
run_mutant M23 "13 with an agent named title"
mutate "${MODULE}" '...FORWARDED_IDENTITY_HEADERS.map((name) => fields.headers[name]),' '...FORWARDED_IDENTITY_HEADERS.map((name) => fields.headers[name] || null),'
run_mutant M24 "V1 chat-blank-role message" module
mutate "${MODULE}" 'return identity.model !== null && identity.model === bodyModel;' 'return identity.model === null || identity.model === bodyModel;'
run_mutant M25 "13 a null model on a chat POST: 401"
mutate "${MODULE}" 'const used = this.replay.use(parsed.kid, parsed.nonce!, parsed.ts, now);' 'const used = "ok" as string;'
run_mutant M26 "4b the same request signature again: 401 replayed"
mutate "${MODULE}" '      if (parsed.ts <= this.processStart + RESTART_MARGIN_SECONDS) return refuse("identity_signature_before_restart", parsed.kid);
' ''
run_mutant M27 "4b a request signature from before the restart"
mutate "${CORE_IDENTITY}" '  return consoleIdentitySet(config) || multiUserEnabled(config);' '  return consoleIdentitySet(config);'
run_mutant M28 "16 unsigned Admin claim: 401"
mutate "${CORE_IDENTITY}" '  return Buffer.from(sessionKey, "utf8").toString("base64url").toLowerCase().startsWith(USER_CONSOLE_FILE_PREFIX);' '  return decodeURIComponent(sessionKey).startsWith("agent:console:console:non-owner:");'
run_mutant M29 "12 HTTP history \(case variant\): 403"

# --- The nonce set, the pre-read cap, the doctor, the start log, status, lists, upgrades, validation, keys
mutate "${MODULE}" '    if (this.held.size >= this.max) return "full";
' ''
run_mutant M30 "N1 full set refused" module
mutate "${MODULE}" 'const read = await readBodyUpTo(req, SIGNED_REQUEST_BODY_MAX_BYTES);' 'const read = await readBodyUpTo(req, Number.MAX_SAFE_INTEGER);'
run_mutant M31 "B1 a body over 12 MiB: 413" module
mutate "${DOCTOR}" '  if (consoleIdentityLockedOut(config)) {' '  if (false) {'
run_mutant M32 "16 the doctor doesn't fail"
mutate "${GATEWAY}" '  logConsoleIdentityAtStart(loadGatewayConfig().config);
' ''
run_mutant M33 "16 no start log line"
mutate "${GATEWAY}" '      identity: identityStatusOf(req),' '      identity: { signed: false, verified: false, kid: null },'
run_mutant M34 "17 /admin/status: signed and verified"
mutate "${GATEWAY}" '  return consoleIdentityEnforced(config) ? sessions.filter((session) => !namesUserConsoleSession(session.sessionKey)) : sessions;' '  return sessions;'
run_mutant M35 "12 HTTP sessions list leaves out the User's session"
mutate "${GATEWAY}" '  void forwardedIdentityCheck.checkUpgrade(req, loadGatewayConfig().config).then((refusal) => {' '  void Promise.resolve(undefined as IdentityRefusal | undefined).then((refusal) => {'
run_mutant M36 "WS an upgrade with an unsigned claim is refused"
mutate "${VALIDATION}" '  if (consoleIdentityEnforced(config) && defaultSessionKey !== beforeDefault && namesUserConsoleSession(defaultSessionKey)) {' '  if (false) {'
run_mutant M37 "12 session.defaultSessionKey set to a User's conversation: 422"
mutate "${VALIDATION}" '  issues.push(...consoleIdentityConfigIssues(config, options.before));
' ''
run_mutant M38 "C1 config validation reports a malformed key" module
mutate "${MODULE}" '  if (entries.length > CONSOLE_IDENTITY_MAX_KEYS) return keys;
' ''
run_mutant M39 "K1 a third key verifies nothing" module

# --- Each site's User-session check
mutate "${GATEWAY}" '  if (audience === "owner" && refusesUserSession(config, metadata.sessionKey, sessionKey)) return' '  if (false) return'
run_mutant M40 "12 owner metadata.sessionKey \(key\): 403"
mutate "${GATEWAY}" '    if (refusesUserSession(loadGatewayConfig().config, input.sessionKey, sessionKey)) {' '    if (false) {'
run_mutant M41 "12 REST runs route \(key\): 403"
RPC_SITE='    if (refusesUserSession(loadedConfig.config, params.sessionKey, sessionKey)) return sessionRefused();'
# The four RPC sites in file order: chat.history, chat.inject, chat.send, chat.abort.
for spec in "M42|1|12 RPC over HTTP chat.history \(key\): 403" "M43|2|12 RPC over HTTP chat.inject \(key\): 403" "M44|3|12 RPC over HTTP chat.send \(key\): 403" "M45|4|12 RPC over HTTP chat.abort \(key\): 403"; do
  IFS='|' read -r mid nth expected <<<"${spec}"
  mutate "${GATEWAY}" "${RPC_SITE}" '' "${nth}" 4
  run_mutant "${mid}" "${expected}"
done
mutate "${GATEWAY}" '    if (refusesUserSession(loadedConfig.config, url.searchParams.get("sessionKey"), sessionKey)) {' '    if (false) {'
run_mutant M46 "12 HTTP history \(key\): 403"
HTTP_SITE='    if (refusesUserSession(loadedConfig.config, input.sessionKey, sessionKey)) {'
# The three HTTP sites in file order: /chat/send, /chat/abort, /chat/inject.
for spec in "M47|1|12 HTTP send \(key\): 403" "M48|2|12 HTTP abort \(key\): 403" "M49|3|12 HTTP inject \(key\): 403"; do
  IFS='|' read -r mid nth expected <<<"${spec}"
  mutate "${GATEWAY}" "${HTTP_SITE}" '    if (false) {' "${nth}" 3
  run_mutant "${mid}" "${expected}"
done

# --- The check itself, the stashed body, logging, header strictness
mutate "${GATEWAY}" '  const identityRefusal = await forwardedIdentityCheck.check(req, loadGatewayConfig().config);' '  const identityRefusal = undefined as IdentityRefusal | undefined;'
run_mutant M50 "2 unsigned claim on chat: 401"
mutate "${GATEWAY}" '  const stashed = stashedRequestBody(req);
  if (stashed) {
    if (stashed.byteLength > maxBytes) throw new Error("request body too large");' '  const stashed = undefined as Buffer | undefined;
  if (stashed) {
    if (stashed.byteLength > maxBytes) throw new Error("request body too large");'
run_mutant M51 "4 control: the signed write is applied"
mutate "${GATEWAY}" '  const stashed = stashedRequestBody(req);
  if (stashed) return Promise.resolve(' '  const stashed = undefined as Buffer | undefined;
  if (stashed) return Promise.resolve('
run_mutant M52 "4 a signed upload's body reaches the route"
mutate "${MODULE}" '      this.logRefusal(code, req, kid, headers["x-mindstone-user-id"]);' ''
run_mutant M53 "11 the gateway log records refusals"
mutate "${MODULE}" '    const user = userId ? createHash("sha256").update(userId).digest("hex").slice(0, 8) : "-";' '    const user = userId ? userId : "-";'
run_mutant M54 "11 no claimed user id in the refusal lines"
mutate "${MODULE}" '    if (encodeURIComponent(model) !== modelText) return undefined;' ''
run_mutant M55 "V3 model-not-canonical" module
mutate "${MODULE}" 'if (signature.length !== 64 || signature.toString("base64url") !== sigText) return undefined;' 'if (signature.length !== 64) return undefined;'
run_mutant M56 "V3 sig-not-canonical" module
mutate "${MODULE}" 'if (scope === "chat" ? nonceText !== "" : !REQUEST_NONCE.test(nonceText)) return undefined;' 'if (scope !== "chat" && !REQUEST_NONCE.test(nonceText)) return undefined;'
run_mutant M57 "P1 a chat signature signed with a nonce refused" module
mutate "${MODULE}" '    if (scope !== "chat") return undefined;
' ''
run_mutant M58 "P1 a request signature signed with a model refused" module

# --- Signed values the gateway would change before acting on them
mutate "${MODULE}" '  if (!identityValuesAsActedOn(input.headers)) return { ok: false, code: "identity_signature_invalid" };
' ''
run_mutant M59 "3d a signed user id with a trailing no-break space: 401"
mutate "${MODULE}" 'value !== value.normalize("NFKC") || ' ''
run_mutant M60 "V3 signed-user-id-full-width" module
mutate "${MODULE}" '    if (value !== null && value !== value.trim()) return false;' '    if (value !== null && false) return false;'
run_mutant M61 "V3 signed-conversation-trailing-nbsp" module
mutate "${MODULE}" ' || NORMALISED_AWAY.test(value)' ''
run_mutant M62 "V3 signed-user-id-zero-width" module

# --- Review round 1: the key setting's shapes, the stored default session, logging, a user id without a role, and
# the rules the suite didn't name yet
SESSION_RESOLVER="packages/mindstone-core/src/routing/session.ts"
mutate "${CORE_IDENTITY}" '  return consoleIdentitySet(config) || multiUserEnabled(config);' '  return consoleIdentityKeyEntries(config).length > 0 || multiUserEnabled(config);'
run_mutant M63 "18 string key setting: an unsigned Admin claim 401"
mutate "${SESSION_RESOLVER}" '  if (consoleIdentityEnforced(config) && namesUserConsoleSession(typeof configured === "string" ? configured.trim() : configured)) return undefined;
' ''
run_mutant M64 "12b a stored default naming a User's conversation is ignored"
mutate "${DOCTOR}" '      check(checks, "fail", "session.defaultSessionKey",' '      if (false) check(checks, "fail", "session.defaultSessionKey",'
run_mutant M65 "12b the doctor fails on the stored default"
mutate "${GATEWAY}" '    if (identity.state === "signed") forwardedIdentityCheck.logRefusal("identity_signature_invalid", req, identity.kid, identity.headers["x-mindstone-user-id"]);
' ''
run_mutant M66 "19 a model-rule refusal is logged"
mutate "${MODULE}" '  if (input.headers["x-mindstone-user-id"] !== null && input.headers["x-mindstone-user-role"] === null) return { ok: false, code: "identity_signature_invalid" };
' ''
run_mutant M67 "V3 signed-user-id-without-role" module
mutate "${MODULE}" 'const bearing = signatureSent || FORWARDED_IDENTITY_HEADERS.some((name) => headers[name] !== null);' 'const bearing = signatureSent || headers["x-mindstone-user-id"] !== null || headers["x-mindstone-user-role"] !== null;'
run_mutant M68 "E1 a conversation id alone is identity-bearing" module
mutate "${MODULE}" '  return { chat: turn || models, request: !turn };' '  return { chat: turn || models, request: true };'
run_mutant M69 "S1 request on POST /v1/chat/completions" module
mutate "${MODULE}" '    for (const [id, until] of this.held) if (now > until) this.held.delete(id);' '    for (const [id] of this.held) this.held.delete(id);'
run_mutant M70 "N1 set: held until ts\+32" module
mutate "${MODULE}" '    this.held.set(id, ts + REPLAY_HOLD_SECONDS);' '    this.held.set(id, ts + 1);'
run_mutant M71 "N1 set: repeat at ts\+32 still refused" module
mutate "${CORE_IDENTITY}" '  } catch {
    return true;
  }
  return Buffer.from(sessionKey' '  } catch {
    return false;
  }
  return Buffer.from(sessionKey'
run_mutant M72 "SK1 a malformed % sequence refused" module
mutate "${MODULE}" 'if (parsed.ts <= this.processStart + RESTART_MARGIN_SECONDS)' 'if (parsed.ts < this.processStart + RESTART_MARGIN_SECONDS)'
run_mutant M73 "R1 restart edge floor\(start\)\+2 refused" module
mutate "${MODULE}" 'if (parsed.ts < input.now - window.back || ' 'if (parsed.ts <= input.now - window.back || '
run_mutant M74 "V2 chat-oldest" module
mutate "${CORE_IDENTITY}" '  return consoleIdentityEnforced(config) && consoleIdentityUsableKeyCount(config) === 0;' '  return multiUserEnabled(config) && consoleIdentityKeyEntries(config).length === 0;'
run_mutant M75 "18 string key setting: the doctor fails"
mutate "${MODULE}" '      return identityRefusal(code);
    };' '      return { ...identityRefusal(code), error: identityRefusal(code).error + (consoleIdentityKeys(config).size === 0 ? " No Console key is configured." : "") };
    };'
run_mutant M76 "E1 a locked-out refusal says the same as any other" module
mutate "${MODULE}" '      setTimeout(() => req.destroy(), 2000).unref();
' ''
run_mutant M77 "B1 a sender past 12 MiB is refused and its connection closes within 2 s" module

# --- Round 2: a private key in the config view, the doctor's entry and name checks, null, the Pi adapter's default
PI_ADAPTER="packages/mindstone-pi-adapter/src/index.ts"
mutate "${ADMIN_API}" '  if (typeof value === "string" && PRIVATE_KEY_TEXT.test(value)) return { set: true };
' ''
mutate "${ADMIN_API}" ' || PRIVATE_KEY_TEXT.test(item)) return { set: true };' ') return { set: true };'
run_mutant M78 "9b GET /admin/config shows no private key && MK1 a private key in publicKeys is masked"
mutate "${DOCTOR}" '    if (entryIssues.length) check(checks, "fail", "identity.consoleKey.entries",' '    if (false) check(checks, "fail", "identity.consoleKey.entries",'
run_mutant M79 "9b the doctor fails on a stored private key, by place"
mutate "${CORE_IDENTITY}" '  if (block === null || typeof block !== "object" || Array.isArray(block)) return true;' '  if (block === null) return false;
  if (typeof block !== "object" || Array.isArray(block)) return true;'
run_mutant M80 "18 null key setting: an unsigned Admin claim 401 && E1 a null block: enforced with no usable key"
mutate "${DOCTOR}" '    if (misnamed.length) check(' '    if (false) check('
run_mutant M81 "18 a misnamed block: the doctor warns and names it"
mutate "${PI_ADAPTER}" '  const sessionKey = storedDefaultSessionKey(config) ?? "agent:default:main";' '  const sessionKey = config?.session?.defaultSessionKey ?? "agent:default:main";'
run_mutant M82 "SK3 the Pi adapter's default session ignores a stored User conversation where enforced" module
mutate "${GATEWAY}" 'consoleIdentity: { keyIds: [...consoleIdentityKeys(gateConfig.config).keys()] }' 'consoleIdentity: { keyIds: [] as string[] }'
run_mutant M83 "9b GET /admin/config lists the key ids that verify"
mutate "${DOCTOR}" '    if (privatePlaces.length) check(' '    if (false) check('
run_mutant M84 "9b the doctor fails on a private key beside the keys, by place"
mutate "${CORE_IDENTITY}" 'const LOOKS_LIKE_KEY_SETTING = (key: string): boolean => /^console/i.test(key) || /identity/i.test(key);' 'const LOOKS_LIKE_KEY_SETTING = (key: string): boolean => /identity/i.test(key);'
run_mutant M85 "18 a misspelled block name \(consoleIdentiy\): the doctor warns and names it"
mutate "${CORE_IDENTITY}" '  return consoleIdentitySet(config) || multiUserEnabled(config);' '  const block = (config?.gateway as { consoleIdentity?: { publicKeys?: unknown } } | undefined)?.consoleIdentity;
  if (block && Array.isArray(block.publicKeys) && block.publicKeys.length === 0) return false;
  return consoleIdentitySet(config) || multiUserEnabled(config);'
run_mutant M86 "E1 an empty key list with multiUser on: an unsigned claim refused && 16b an empty key list, flag on: an unsigned owner turn to their User agent: 401 && 16b an empty key list, flag on: nothing stored"

# --- The readers
mutate "${MODULE}" '  const headers = recordedHeaders(req);
  if (!headers) return {};' '  const headers = Object.fromEntries(FORWARDED_IDENTITY_HEADERS.map((name) => [name, (req.headers[name] as string | undefined) ?? null])) as ForwardedIdentityHeaders;
  if (!headers) return {};'
run_mutant UM14 "U1 forwardedUserOf reads the record" module
mutate "${MODULE}" '  const role = recordedHeaders(req)?.["x-mindstone-user-role"];' '  const role = req.headers["x-mindstone-user-role"] as string | undefined;'
run_mutant UM14b "U1 roleHeaderSentOf reads the record" module
mutate "${ADMIN_API}" '  const admin = input.userRole?.trim().toLowerCase() === "admin";' '  const admin = headerValue(input.headers, "x-mindstone-user-role")?.toLowerCase() === "admin";'
run_mutant UM15 "U1 decideAdminAccess reads the recorded role" module
mutate "${MODULE}" '  const user = forwardedUserOf(req);
  return { userId: user.userId, conversationId: user.conversationId };' '  return { userId: req.headers["x-mindstone-user-id"] as string | undefined, conversationId: req.headers["x-mindstone-conversation-id"] as string | undefined };'
run_mutant UM16 "U1 usageAttributionOf reads the record" module

# --- #713: the doctor's identity check, and the doctor's exit on a failed check (each checked on its captured output)
mutate "${DOCTOR}" '    check(checks, "fail", "identity.consoleKey", consoleIdentitySet(config)' '    if (false) check(checks, "fail", "identity.consoleKey", consoleIdentitySet(config)'
run_mutant M87 "18 string key setting: the doctor fails && 18 misspelled key setting: the doctor fails && 18 null key setting: the doctor fails"
mutate "${CLI}" '    if (!report.ok) process.exitCode = 1;
' ''
run_mutant M88 "18 string key setting: the doctor exits non-zero && 18 misspelled key setting: the doctor exits non-zero && 18 null key setting: the doctor exits non-zero && 12b the doctor exits non-zero on the stored default"
mutate "${SMOKE}" '  if [[ "${1:-}" != "--no-wait" ]]; then while [[ "$(date +%s)" -le "$((ready + 3))" ]]; do sleep 0.25; done; fi' '  if [[ "${1:-}" != "--no-wait" ]]; then while [[ "$(date +%s)" -le "$((launched + 3))" ]]; do sleep 0.25; done; fi'
run_mutant M89 "4c the first signed request after a delayed gateway start: 200" smoke

# --- #770: the identity check's 413 is logged like every other refusal
mutate "${MODULE}" '        this.logRefusal("request_too_large", req, parsed.kid, headers["x-mindstone-user-id"]);
' ''
run_mutant M90 "11 the gateway log records the identity check's 413"
mutate "${MODULE}" '      chunks.length = 0;
' '      (req as unknown as { bodyHead?: string }).bodyHead = Buffer.concat(chunks).subarray(0, 64).toString("utf8");
      chunks.length = 0;
'
mutate "${MODULE}" '    this.log(`[identity] refused ${code}: ${req.method ?? "?"} ${path} kid=${kid ?? "-"} user=${user}${held}`);' '    this.log(`[identity] refused ${code}: ${req.method ?? "?"} ${path} kid=${kid ?? "-"} user=${user}${held}${code === "request_too_large" ? ` body=${(req as unknown as { bodyHead?: string }).bodyHead}` : ""}`);'
run_mutant M91 "11 no over-limit body in the logs"
mutate "${MODULE}" '    this.log(`[identity] refused ${code}: ${req.method ?? "?"} ${path} kid=${kid ?? "-"} user=${user}${held}`);' '    this.log(`[identity] refused ${code}: ${req.method ?? "?"} ${path} kid=${kid ?? "-"} user=${user}${held}${code === "request_too_large" ? ` ${String(req.headers[IDENTITY_SIGNATURE_HEADER])}` : ""}`);'
run_mutant M92 "11 no signature in the logs"
if anchors_only; then anchors_finish signed-identity "exactly once, or where N is named the Nth occurrence of OLD, which occurs exactly T times"; fi

# Every mutant in this file, each killed: a run with none, or (unfiltered) with fewer, fails. MUTATION_EXPECT overrides
# the count for a filtered run (the harness self-test).
EXPECTED_MUTANTS=93
if (( killed == 0 )); then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
expected_count="${MUTATION_EXPECT:-}"
if [[ -z "${expected_count}" && -z "${ONLY:-}" ]]; then expected_count="${EXPECTED_MUTANTS}"; fi
if [[ -n "${expected_count}" && "${killed}" -ne "${expected_count}" ]]; then echo "ERROR: ${killed} of ${expected_count} mutants ran" >&2; exit 1; fi
echo "Signed forwarded identity mutation check passed: ${killed} mutants killed by name (${killed_ids[*]+${killed_ids[*]}})."
completed=1
