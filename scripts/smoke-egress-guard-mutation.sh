#!/usr/bin/env bash
# Mutation check for smoke:egress-guard: each mutant below removes one branch of the outbound guard, and the smoke
# must fail on it with the named check. A mutant that doesn't build is an error here, never a kill; so is a smoke
# that is stopped or doesn't reach its end. Run it alone: it rewrites the guard's source for a moment and puts it back
# (checked by checksum) when it ends, however it ends.
#   GD   the global dispatcher (fetch, WebSocket handshakes) isn't guarded
#   GF   fetch no longer guards a global dispatcher set after the guard
#   GW   a WebSocket no longer guards a global dispatcher set after the guard
#   GU   Pi's undici isn't loaded at install (it replaces Node's dispatcher when Pi loads it); not applicable, and left
#        out of the count, on a Node whose own fetch already sets the v2 global dispatcher slot
#   GO   a fetch given its own dispatcher isn't checked
#   HE   an http(s) request isn't checked when it ends
#   HF   flushHeaders sends without a check
#   HW   a body over the bound isn't refused as it is written
#   HT   an http(s) request's address isn't taken where its agent queues it
#   HA   an http(s) request isn't checked before it connects (a CONNECT reaches the proxy)
#   HD   a request with no agent (the ws library) doesn't get its address from its arguments
#   HP   an agent's proxy isn't taken
#   HX   the address connected to isn't taken as the proxy of a whole-URL path
#   H2   an HTTP/2 request's headers aren't checked
#   HB   an HTTP/2 request's body isn't checked
#   HM   http2's connect taken as an ES module import isn't guarded
#   WS   a WebSocket message isn't checked
#   WK   a WebSocket message of a kind the guard can't read is sent
#   MU   the URL isn't matched
#   MD   the decoded URL isn't matched
#   MB   Authorization: Basic isn't decoded
#   NR   the value as is isn't matched
#   NJ   its JSON-escaped form isn't matched
#   N6   its base64 isn't matched
#   NC   the base64 of `value:` isn't matched
#   NU   its base64url isn't matched
#   PX   a proxy that isn't allowed is let through
#   FI   owner records that can't be read refuse every request again (not per value)
#   FG   one stored secret that can't be read refuses every request again (the whole store fails closed)
#   FO   one stored secret that can't be read stops every other value being matched
#   FU   a value read before its file became unreadable is dropped
#   FD   a folder that can't be listed drops the values read before
#   FB   a body over the bound, given whole, is checked as far as it goes
#   FS   a streamed body is read on past the bound
#   FA   an address that doesn't parse is sent
#   FK   a body of a kind the guard can't read is sent
#   AN   a secret with no owner may go to loopback
#   AD   a hosted key's built-in addresses are another provider's
#   AS   a domain suffix matches without its dot (a lookalike domain)
#   AR   a refusal isn't recorded for /admin/models
#   The encoders the gateway and Pi use, one mutant each (killed by that encoder's case):
#   NW   URLSearchParams' form encoding (application/x-www-form-urlencoded) isn't matched in a body
#   MQ   URLSearchParams in a query isn't matched (neither its form nor the decoded URL)
#   EU   encodeURIComponent in the URL isn't matched
#   EH   encodeURIComponent in a header isn't matched
#   EJ   JSON.stringify's escaping isn't matched
#   EF   a FormData (multipart) part isn't matched
#   EB   a raw header value isn't matched
#   FR   a value read before is dropped when its unreadable file is renamed
#   Q6   with the folder unlistable, the secrets the owner records name aren't read by their path
#   Q26  with the folder unsearchable, a listed name that can't be looked at drops its value read before
#   NA   a value inside a longer base64 or base64url text is matched only on a 3-byte boundary (the Gmail reply)
#   NQ   the AWS SDK's query form (STS) isn't matched
#   RC   a kept value keeps where it could go when first read, not last
#   RD   a kept value keeps its addresses while the owner records can't be read
#   RF   a kept value's old addresses override the current owner's
#   NE   inside a longer base64 text, the end edge keeps the last group's partly determined characters
#   NS   inside a longer base64 text, the start edge takes floor, not ceil (a character mixed with the byte before)
#   NV   inside a longer base64 text, the base64url form of the core is dropped
#   Production order (no router, the request addressed to https://ollama.com, a MockAgent under the guard):
#   OF   the address comparison is flipped (the key bound to https://ollama.com is refused there)
#   OA   every stored value is let through (the key bound elsewhere reaches https://ollama.com)
# MUTANT_ONLY="GD HE" runs just those (exact ids); SKIP_UNMUTATED=1 skips the unmutated run.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-egress-guard-mutation.XXXXXX")"
GUARD="packages/mindstone-gateway/src/egress-guard.ts"
OWNERS="packages/mindstone-core/src/security/secret-owners.ts"
FILES=("${GUARD}" "${OWNERS}")
for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
BUILT="packages/mindstone-gateway/dist/egress-guard.js"
BUILT_OWNERS="packages/mindstone-core/dist/security/secret-owners.js"
built_sums() { shasum -a 256 "${BUILT}" "${BUILT_OWNERS}"; }
build() { npx tsc -b packages/mindstone-gateway; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
cleanup() {
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sums)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built guard differs from the clean build after the run" >&2; exit 1; fi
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

echo "== Outbound guard mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sums)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-egress-guard.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="GD GF GW GU GO HE HF HW HT HA HD HP HX H2 HB HM WS WK MU MD MB NR NJ N6 NC NU PX FI FG FO FU FD FB FS FA FK AN AD AS AR NW MQ EU EH EJ EF EB FR Q6 Q26 NA NQ RC RD RF NE NS NV OF OA"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
# GU removes the guard's early load of Pi's undici. That load matters only on a Node whose own fetch leaves the v2
# global dispatcher slot unset (its bundled undici sets only the v1 slot): there, Pi's undici sets its own global
# dispatcher when it loads, after the guard. On a Node whose own fetch already sets the v2 slot, Pi's undici leaves
# the global dispatcher alone, GU changes nothing, and it is reported as not applicable here, never as killed.
GU_APPLIES="$(node -e 'void globalThis.Headers; process.stdout.write(globalThis[Symbol.for("undici.globalDispatcher.2")] === undefined ? "1" : "0")')"
if [[ "${GU_APPLIES}" != "1" && " ${SELECTED} " == *" GU "* ]]; then
  echo "-- GU not applicable on node $(node -v) (bundled undici $(node -p process.versions.undici)): its own fetch sets the v2 global dispatcher, so Pi's undici leaves it alone"
  SELECTED=" ${SELECTED} "
  SELECTED="$(xargs <<<"${SELECTED// GU / }")"
fi
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
run_mutant() {
  local id="$1" expected="$2"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  node --check "${BUILT}" || { echo "ERROR ${id}: the built guard does not parse" >&2; exit 1; }
  node --check "${BUILT_OWNERS}" || { echo "ERROR ${id}: the built secret owners module does not parse" >&2; exit 1; }
  [[ "$(built_sums)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built guard" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 perl -e 'alarm shift; exec @ARGV' 240 ./scripts/smoke-egress-guard.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  # The smoke prints EGRESS_DONE when it ran to its end; anything else (stopped, timed out, crashed) is no kill.
  if ! grep -q "^EGRESS_DONE count=[0-9]* failures=[1-9][0-9]*$" <<<"${out}"; then echo "ERROR ${id}: the smoke did not run to its end (status ${status}): not a kill" >&2; tail -5 <<<"${out}" >&2; exit 1; fi
  if ! grep -Eq "${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected check /${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "${expected}" <<<"${out}" | cut -c1-200)"
  killed=$((killed + 1))
  restore
}

if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

mutate "${GUARD}" '    if (current && !(current as { [GUARDED]?: boolean })[GUARDED]) holder[symbol] = guardDispatcher(current, undefined);' '    if (current && String(symbol) === "-") holder[symbol] = guardDispatcher(current, undefined);'
run_mutant GD "^FAIL\[fetch: Bearer \(as is\)\] to another address"
mutate "${GUARD}" '    guardGlobalDispatchers();
    if (init?.dispatcher' '    if (init?.dispatcher'
run_mutant GF "^FAIL\[later dispatcher: fetch\]"
mutate "${GUARD}" '        guardGlobalDispatchers();
        return Reflect.construct' '        return Reflect.construct'
run_mutant GW "^FAIL\[later dispatcher: WebSocket\]"
mutate "${GUARD}" '"vendor/pi/packages/coding-agent/package.json"))("undici");' '"vendor/pi/packages/coding-agent/package.json")).resolve("undici");'
run_mutant GU "^FAIL\[Pi's undici: guarded on every path\]"
mutate "${GUARD}" '    if (init?.dispatcher && !(init.dispatcher as { [GUARDED]?: boolean })[GUARDED]) {' '    if (init?.dispatcher && !(init.dispatcher as { [GUARDED]?: boolean })[GUARDED] && String(init.dispatcher) === "-") {'
run_mutant GO "^FAIL\[fetch: its own dispatcher\]"
mutate "${GUARD}" '    const refusal = requestRefusal(this, body);' '    const refusal = requestRefusal(this, body) && undefined;'
run_mutant HE "^FAIL\[http.request: chunked body\] to another address"
mutate "${GUARD}" '    const refusal = requestRefusal(this, undefined);' '    const refusal = requestRefusal(this, undefined) && undefined;'
run_mutant HF "^FAIL\[http.request: flushHeaders\] to another address"
mutate "${GUARD}" '    if (held.size > EGRESS_MAX_BODY_BYTES) {' '    if (held.size > EGRESS_MAX_BODY_BYTES * 4) {'
run_mutant HW "^FAIL\[fail closed: http body as written\]"
mutate "${GUARD}" '      request[TARGET] = { url: new URL(`${protocol}//${host}:${String(options.port ?? "")}`), ...(proxy ? { proxy } : {}) };' '      request[TARGET] = { url: new URL(`${protocol}//${host}:1`), ...(proxy ? { proxy } : {}) };'
run_mutant HT "^FAIL\[http.request: chunked body\] to its own address"
mutate "${GUARD}" '    const early = requestRefusal(request, undefined);' '    const early = requestRefusal(request, undefined) && undefined;'
run_mutant HA "^FAIL\[https.request: through an HTTPS proxy agent\] the proxy was connected to"
mutate "${GUARD}" '        pendingTarget = directTarget(args, defaultProtocol);' '        pendingTarget = directTarget(args, defaultProtocol) && undefined;'
run_mutant HD "^FAIL\[ws library: the handshake\] to its own address"
mutate "${GUARD}" '  if (!agent || agent === http.globalAgent || agent === https.globalAgent) return undefined;' '  if (agent || agent === http.globalAgent || agent === https.globalAgent) return undefined;'
run_mutant HP "^FAIL\[http.request: through a proxy agent\] to another address"
mutate "${GUARD}" '    const proxy = target.proxy ?? (absolute && requestOrigin(url) !== requestOrigin(target.url) ? target.url : undefined);' '    const proxy = target.proxy;'
run_mutant HX "^FAIL\[http.request: an unbound forward proxy\]"
mutate "${GUARD}" '      const refusal = egressRefusal({ url, headers: pairs, via: "http2" });' '      const refusal = egressRefusal({ url, headers: pairs, via: "http2" }) && undefined;'
run_mutant H2 "^FAIL\[http2: header, the stream ended later\] to another address"
mutate "${GUARD}" '        const bodyRefusal = egressRefusal({ url, headers: pairs, body, via: "http2" });' '        const bodyRefusal = egressRefusal({ url, headers: pairs, body, via: "http2" }) && undefined;'
run_mutant HB "^FAIL\[http2: body\] to another address"
mutate "${GUARD}" '  syncBuiltinESMExports();
}' '  void syncBuiltinESMExports;
}'
run_mutant HM "^FAIL\[http2: an ES module import\]"
mutate "${GUARD}" '    const refusal = egressRefusal({ url, headers: [], body, via: "websocket" });' '    const refusal = egressRefusal({ url, headers: [], body, via: "websocket" }) && undefined;'
run_mutant WS "^FAIL\[WebSocket: a message\] to another address"
mutate "${GUARD}" '    else throw new EgressRefusedError(refusedFailClosed("a WebSocket message of a kind the gateway can'"'"'t check"));' '    else return originalSend.call(this, data);'
run_mutant WK "^FAIL\[fail closed: WebSocket message kind\]"
mutate "${GUARD}" '  if (entry.needles.some((needle) => urlText.includes(needle)) || urlDecoded.includes(entry.value)) return true;' '  if (urlText === "-") return true;'
run_mutant MU "^FAIL\[fetch: base64 of value: in the query\] to another address"
mutate "${GUARD}" ' || urlDecoded.includes(entry.value)) return true;' ') return true;'
run_mutant MD "^FAIL\[fetch: in the URL path\] to another address"
mutate "${GUARD}" '    if (basic && Buffer.from(basic[1]!, "base64").toString("utf-8").includes(entry.value)) return true;' '    if (basic && basic.length < 0) return true;'
run_mutant MB "^FAIL\[fetch: Basic user:value, a short value\] to another address"
mutate "${GUARD}" 'new Set([value, encoded, ' 'new Set([encoded, encoded, '
run_mutant NR "^FAIL\[fetch: as is in the body\] to another address"
mutate "${GUARD}" 'JSON.stringify(value).slice(1, -1), base64' 'value, base64'
run_mutant NJ "^FAIL\[fetch: JSON-escaped in the body\] to another address"
mutate "${GUARD}" ', base64(value), base64(`' ', value, base64(`'
run_mutant N6 "^FAIL\[fetch: base64 in the body, a short value\] to another address"
mutate "${GUARD}" 'base64(`${value}:`), ' 'value, '
run_mutant NC "^FAIL\[fetch: base64 of value: in the query, a short value\] to another address"
mutate "${GUARD}" ', base64(value).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")])' ', value])'
run_mutant NU "^FAIL\[fetch: base64url in the body, a short value\] to another address"
mutate "${GUARD}" '    const proxyAllowed = request.proxy === undefined || (' '    const proxyAllowed = request.proxy !== null || ('
run_mutant PX "^FAIL\[http.request: through a proxy agent\] to another address"
mutate "${GUARD}" '  const read = readSecretRecords(dataDir);' '  const read = readSecretRecords(dataDir);
  if (read.error) return { error: read.error };'
run_mutant FI "^FAIL\[unreadable records: not global\]"
mutate "${GUARD}" '  const index = storedSecretValueIndex(dataDir, skippedFiles());' '  const index = storedSecretValueIndex(dataDir, skippedFiles());
  if (index.unreadable.length || index.folderUnreadable) return { error: "the stored secrets can'"'"'t all be read" };'
run_mutant FG "^FAIL\[unreadable file: not global\]"
mutate "${OWNERS}" '      unreadableNames.push(file.name);
      addValues(names, file.name, valuesRead.get(file.path)?.values ?? []);
      continue;' '      unreadableNames.push(file.name);
      return { names: new Map(), unreadable: [file.name] };'
run_mutant FO "^FAIL\[unreadable file: others in the value index\]"
mutate "${OWNERS}" '      addValues(names, file.name, valuesRead.get(file.path)?.values ?? []);' '      addValues(names, file.name, []);'
run_mutant FU "^FAIL\[unreadable file: kept in the value index\]"
mutate "${OWNERS}" '        else addValues(names, entry.name, entry.values);' '        else void entry;'
run_mutant FD "^FAIL\[unlistable folder: kept in the value index\]"
mutate "${GUARD}" '  if (request.body && request.body.length > EGRESS_MAX_BODY_BYTES) return' '  if (request.body && request.body.length > EGRESS_MAX_BODY_BYTES * 4) return'
run_mutant FB "^FAIL\[fail closed: dispatched body\]"
mutate "${GUARD}" '        if (size > EGRESS_MAX_BODY_BYTES) return failHandler' '        if (size < 0) return failHandler'
run_mutant FS "^FAIL\[fail closed: endless body\]"
mutate "${GUARD}" '      return failHandler(handler, refusedFailClosed("a request whose address doesn'"'"'t parse can'"'"'t be checked for stored secrets"));' '      return target.dispatch(options, handler);'
run_mutant FA "^FAIL\[fail closed: address\]"
mutate "${GUARD}" '    if (typeof iterable[Symbol.asyncIterator] !== "function") return failHandler(handler, refusedFailClosed("a request body of a kind the gateway can'"'"'t check"));' '    if (typeof iterable[Symbol.asyncIterator] !== "function") return target.dispatch(options, handler);'
run_mutant FK "^FAIL\[fail closed: body kind\]"
mutate "${GUARD}" '  if (!owner) return [];' '  if (!owner) return [{ loopback: true }];'
run_mutant AN "^FAIL\[no owner\]"
mutate "${GUARD}" 'catalogOrigins(address.slice("default:".length))' 'catalogOrigins("anthropic")'
run_mutant AD "^FAIL\[default address\]"
mutate "${GUARD}" 'host.endsWith(`.${rule.hostSuffix}`)' 'host.endsWith(rule.hostSuffix)'
run_mutant AS "^FAIL\[connector\] Discord's token is allowed at a lookalike domain"
mutate "${GUARD}" '    for (const each of entry.owners) sinkRefusals.set(secretOwnerText(each), message);' '    for (const each of entry.owners.filter(() => false)) sinkRefusals.set(secretOwnerText(each), message);'
run_mutant AR "^FAIL\[shown\]"

mutate "${GUARD}" '  forms.add(new URLSearchParams([["k", value]]).toString().slice(2));' '  void URLSearchParams;'
run_mutant NW "^FAIL\[encoders: URLSearchParams body\]"
mutate "${GUARD}" '  forms.add(new URLSearchParams([["k", value]]).toString().slice(2));' '  void URLSearchParams;'
mutate "${GUARD}" ' || urlDecoded.includes(entry.value)) return true;' ') return true;'
run_mutant MQ "^FAIL\[encoders: URLSearchParams in the query\]"
mutate "${GUARD}" '  if (entry.needles.some((needle) => urlText.includes(needle)) || urlDecoded.includes(entry.value)) return true;' '  if (urlText === "-") return true;'
run_mutant EU "^FAIL\[encoders: encodeURIComponent in the path\]"
mutate "${GUARD}" 'new Set([value, encoded, ' 'new Set([value, value, '
run_mutant EH "^FAIL\[encoders: encodeURIComponent in a header\]"
mutate "${GUARD}" 'JSON.stringify(value).slice(1, -1), base64' 'value, base64'
run_mutant EJ "^FAIL\[encoders: JSON.stringify body\]"
mutate "${GUARD}" 'new Set([value, encoded, ' 'new Set([encoded, encoded, '
run_mutant EF "^FAIL\[encoders: FormData body\]"
mutate "${GUARD}" 'new Set([value, encoded, ' 'new Set([encoded, encoded, '
run_mutant EB "^FAIL\[encoders: a raw header\]"
mutate "${GUARD}" '  for (const [value, kept] of everMatched) if (!index.names.has(value)) entries.push(' '  for (const [value, kept] of everMatched) if (value === "-") entries.push('
run_mutant FR "^FAIL\[unreadable file: renamed, kept\]"
mutate "${OWNERS}" '    for (const name of recorded.error ? [] : recorded.records.keys()) {' '    for (const name of recorded.error !== undefined || recorded.records.size >= 0 ? [] : recorded.records.keys()) {'
run_mutant Q6 "^FAIL\[unlistable folder: read by records\]"
mutate "${OWNERS}" '    if (before && !files.some((file) => file.name === name)) addValues(names, name, before.values);' '    if (before && files.length < 0) addValues(names, name, before.values);'
run_mutant Q26 "^FAIL\[unsearchable folder: kept\]"

mutate "${GUARD}" '  for (let shift = 0; shift < 3; shift += 1) {' '  for (let shift = 0; shift < 0; shift += 1) {'
run_mutant NA "^FAIL\[encoders: Gmail reply, base64url of the message"
mutate "${GUARD}" '  forms.add(encoded.replace(/[!'"'"'()*]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`));' '  void encoded;'
run_mutant NQ "^FAIL\[encoders: AWS query form \(STS\)\]"
mutate "${GUARD}" 'if (!read.error) for (const entry of entries) everMatched.set(entry.value, entry);' 'if (!read.error) for (const entry of entries) if (!everMatched.has(entry.value)) everMatched.set(entry.value, entry);'
run_mutant RC "^FAIL\[kept: last addresses\]"
mutate "${GUARD}" 'entries.push(read.error ? { ...kept, allows: [], unchecked: read.error } : kept)' 'entries.push(kept)'
run_mutant RD "^FAIL\[kept: records unreadable\]"
mutate "${GUARD}" 'allows: read.error ? [] : rules,' 'allows: read.error ? [] : (everMatched.get(value)?.allows ?? rules),'
run_mutant RF "^FAIL\[kept: the current owner wins\]"

mutate "${GUARD}" 'whole.length - 4);' 'whole.replace(/=+$/, "").length);'
run_mutant NE "^FAIL\[encoders: Gmail reply, the value mid-text \(alignment 1\)\]"
mutate "${GUARD}" 'whole.slice(Math.ceil(' 'whole.slice(Math.floor('
run_mutant NS "^FAIL\[encoders: Gmail reply, the value mid-text \(alignment 1\)\]"
mutate "${GUARD}" 'forms.add(core).add(core.replace(/\+/g, "-").replace(/\//g, "_"));' 'forms.add(core);'
run_mutant NV "^FAIL\[encoders: Gmail reply, the value mid-text \(alignment 1\)\]"

mutate "${GUARD}" '  if ("origin" in rule) return requestOrigin(url) === rule.origin;' '  if ("origin" in rule) return requestOrigin(url) !== rule.origin;'
run_mutant OF "^FAIL\[production order: ollama-cloud.key to https://ollama.com, bound there, is allowed\]"
mutate "${GUARD}" '    if (targetAllowed && proxyAllowed) continue;' '    if (targetAllowed || proxyAllowed || request.via !== "-") continue;'
run_mutant OA "^FAIL\[production order: ollama-cloud.key to https://ollama.com, bound elsewhere, is refused\]"

if anchors_only; then anchors_finish egress-guard "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== Outbound guard mutation check passed: ${killed} of ${TOTAL} mutants killed =="
