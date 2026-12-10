#!/usr/bin/env bash
# Stack MCP add-ons smoke (#404): MINDSTONE_STACK_MCP_URLS, the list of plain-http MCP addresses the
# stack's own add-on services have, next to the deck service's MINDSTONE_DECKS_MCP_URL.
#   - the list: each entry trimmed; an entry that is empty, only spaces, has a wildcard, is not an
#     absolute http URL, has credentials, a query or a fragment, or whose host is not a single-label
#     service name (dots, an IP literal) is dropped with its reason; duplicates count once
#   - the match: a server's address is accepted only when it is a listed address exactly, compared the
#     way the deck service's address is (one code path); every near-miss is refused, and for every
#     candidate the list gives the same answer the deck rule gives for the same address
#   - the deck service: the same answers with and without the list; the list never widens it
#   - a call to a listed address goes through the stack-address check (a listed name that doesn't
#     resolve is refused with nothing sent) and never follows a redirect
#   - the doctor: the accepted entries, the stack-address check for each listed host, a warning per
#     dropped entry naming it (credentials masked); the gateway's doctor hosts include the list's
#   - environment only: the same value in the config file, or sent through the admin API, does nothing
#   - through the gateway's admin API, with no private-host opt-in: two add-ons and the deck service
#     are added, listed and allowed, and an owner turn calls each; an unlisted or near-miss address is
#     refused; a listed address that redirects is refused and its target never reached
# Binds gateway port base+120 and stubs on base+121..124. Serialize per smoke protocol. Synthetic only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-stack-mcp.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 120))"
export ADDON_A_PORT="$((SMOKE_PORT_BASE + 121))"
export ADDON_B_PORT="$((SMOKE_PORT_BASE + 122))"
export DECK_PORT="$((SMOKE_PORT_BASE + 123))"
export REDIRECT_PORT="$((SMOKE_PORT_BASE + 124))"
PIDS=()
cleanup() {
  for pid in "${gateway_pid:-}" "${PIDS[@]:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export STACK_SMOKE_TOKEN="stack-mcp-smoke-service-token"
export STACK_SMOKE_ADMIN_TOKEN="stack-mcp-smoke-admin-token"
# No private-host opt-in: the listed addresses must be accepted without it, and nothing else may be.
unset MINDSTONE_ENTERPRISE_PRIVATE_HOSTS MINDSTONE_DECKS_MCP_URL MINDSTONE_STACK_MCP_URLS
cd "${PROJECT_ROOT}"
echo "== Stack MCP add-ons smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then
  npm run build:mindstone >"${TEMP_RUNTIME}/build.log" 2>&1 || { tail -20 "${TEMP_RUNTIME}/build.log"; fail "the build"; }
fi

# --- The list and the match, on their own.
node --input-type=module <<'NODE' || fail "the list rule (see above)"
import * as core from "./packages/mindstone-core/dist/index.js";
const { MCP_STACK_URLS_ENV, mcpStackUrl, mcpStackUrlList, mcpStackAddresses, parseMcpServerUrl } = core;
// Read by name, so a build without it fails the checks below rather than the import.
const mcpStackUrlListRefusal = core.mcpStackUrlListRefusal ?? (() => undefined);
const bad = [];
if (MCP_STACK_URLS_ENV !== "MINDSTONE_STACK_MCP_URLS") bad.push("the variable's name is " + MCP_STACK_URLS_ENV);
const ok = (value, env) => !("error" in parseMcpServerUrl(value, "url", {}, env));
const ENTRY = "http://my-addon:8080/mcp";
const listEnv = { MINDSTONE_STACK_MCP_URLS: ENTRY };
const deckEnv = { MINDSTONE_DECKS_MCP_URL: ENTRY };

// [what, address, accepted?]: the request side against the one entry above.
const matrix = [
  ["the entry itself", ENTRY, true],
  // Spellings the URL parser reads as the same scheme, host, port and path: the deck rule accepts them
  // today, and the connection goes to exactly the listed address. The same answer here, by design.
  ["scheme and host in capitals (not case sensitive)", "HTTP://MY-ADDON:8080/mcp", true],
  ["the port with a leading zero (the same port)", "http://my-addon:08080/mcp", true],
  ["a /./ segment (the same path)", "http://my-addon:8080/./mcp", true],
  ["a /x/../ segment (the same path)", "http://my-addon:8080/x/../mcp", true],
  ["a percent-encoded host letter (the same host)", "http://%6Dy-addon:8080/mcp", true],
  ["a full-width host (the same host)", "http://ｍｙ-addon:8080/mcp", true],
  ["surrounding spaces (the parser trims them)", "  http://my-addon:8080/mcp  ", true],
  ["a percent-encoded dot segment (the parser reads %2e as a dot)", "http://my-addon:8080/%2e/mcp", true],
  // Near-misses: a different address.
  ["the path in capitals", "http://my-addon:8080/MCP", false],
  ["a percent-encoded path letter", "http://my-addon:8080/%6Dcp", false],
  ["an encoded slash", "http://my-addon:8080/x%2F..%2Fmcp", false],
  ["a full-width path letter", "http://my-addon:8080/ｍcp", false],
  ["a trailing slash", "http://my-addon:8080/mcp/", false],
  ["a trailing /.", "http://my-addon:8080/mcp/.", false],
  ["a longer path", "http://my-addon:8080/mcp/x", false],
  ["another path", "http://my-addon:8080/other", false],
  ["no path", "http://my-addon:8080/", false],
  ["a path prefix", "http://my-addon:8080/mc", false],
  ["a different port", "http://my-addon:8081/mcp", false],
  ["the default port", "http://my-addon/mcp", false],
  ["port 80 written out", "http://my-addon:80/mcp", false],
  ["https", "https://my-addon:8080/mcp", false],
  ["ws", "ws://my-addon:8080/mcp", false],
  ["userinfo", "http://user@my-addon:8080/mcp", false],
  ["user and password", "http://u:p@my-addon:8080/mcp", false],
  ["a query", "http://my-addon:8080/mcp?x=1", false],
  ["an empty query", "http://my-addon:8080/mcp?", false],
  ["a fragment", "http://my-addon:8080/mcp#x", false],
  ["a host with a trailing dot", "http://my-addon.:8080/mcp", false],
  ["a host with a domain", "http://my-addon.example:8080/mcp", false],
  ["a longer host", "http://my-addon2:8080/mcp", false],
  ["a host prefix", "http://my-addo:8080/mcp", false],
  ["an IP literal", "http://127.0.0.1:8080/mcp", false],
  ["IPv6 loopback", "http://[::1]:8080/mcp", false],
  ["a different service", "http://other-addon:8080/mcp", false],
  ["the deck service's address", "http://decks:8080/mcp", false],
  ["a wildcard host", "http://*:8080/mcp", false],
  ["not a URL", "my-addon:8080/mcp", false],
  ["empty", "", false],
  ["a number", 7, false],
  ["nothing", undefined, false],
  ["over 500 characters", ENTRY + "/" + "x".repeat(500), false],
];
for (const [what, address, want] of matrix) {
  const list = ok(address, listEnv);
  const deck = ok(address, deckEnv);
  if (list !== want) bad.push(`list: ${what} (${JSON.stringify(address)}) is ${list ? "accepted" : "refused"}`);
  // Exactly as tight as the deck rule: the same answer for every candidate.
  if (list !== deck) bad.push(`list and deck rule differ on ${what}: list ${list}, deck ${deck}`);
  // With nothing set, every one is refused (none is a public https address).
  if (ok(address, {})) bad.push(`with nothing set, ${what} is accepted`);
}
console.log(`request matrix: ${matrix.length} candidates, list equals the deck rule on each`);

// The entries: each kind of bad entry is dropped with its reason, the rest are kept.
const entries = [
  ["   ", "empty"], ["\t", "empty"],
  ["http://*:8080/mcp", "wildcard"], ["http://my-addon:8080/*", "wildcard"], ["http://my-*:8080/mcp", "wildcard"], ["*", "wildcard"],
  ["my-addon:8080/mcp", "not plain http"], ["//my-addon:8080/mcp", "not an absolute URL"], ["/mcp", "not an absolute URL"], ["http://", "not an absolute URL"],
  ["https://my-addon:8080/mcp", "not plain http"], ["ftp://my-addon/mcp", "not plain http"], ["ws://my-addon/mcp", "not plain http"],
  ["http://user@my-addon:8080/mcp", "credentials"], ["http://u:p@my-addon:8080/mcp", "credentials"], ["http://:p@my-addon:8080/mcp", "credentials"],
  ["http://my-addon:8080/mcp?x=1", "query or fragment"], ["http://my-addon:8080/mcp?", "query or fragment"], ["http://my-addon:8080/mcp#", "query or fragment"], ["http://my-addon:8080/mcp#f", "query or fragment"],
  ["http://127.0.0.1:8080/mcp", "IP address"], ["http://10.0.0.5:8080/mcp", "IP address"], ["http://[::1]:8080/mcp", "IP address"], ["http://[fd00::1]:8080/mcp", "IP address"], ["http://2130706433:8080/mcp", "IP address"], ["http://0x7f.1:8080/mcp", "IP address"],
  ["http://my-addon.example:8080/mcp", "single-label"], ["http://my-addon.:8080/mcp", "single-label"], ["http://a.b:8080/mcp", "single-label"], ["http://-addon:8080/mcp", "single-label"], ["http://addon-:8080/mcp", "single-label"], ["http://my~addon:8080/mcp", "single-label"], ["http://" + "a".repeat(64) + ":8080/mcp", "single-label"],
  ["http://my-addon:8080/" + "x".repeat(500), "longer than 500"],
];
for (const [entry, why] of entries) {
  const env = { MINDSTONE_STACK_MCP_URLS: entry };
  const parsed = mcpStackUrlList(env);
  if (parsed.addresses.length !== 0) bad.push(`a bad entry is kept: ${JSON.stringify(entry)}`);
  // A whitespace-only value is one empty entry; every other bad value is one entry with its reason.
  if (parsed.problems.length !== 1 || !parsed.problems[0].reason.includes(why)) bad.push(`${JSON.stringify(entry)} is dropped for ${JSON.stringify(parsed.problems.map((p) => p.reason))}, not "${why}"`);
  // And nothing at all is accepted under it, not even the address it names.
  if (entry.trim() && ok(entry, env)) bad.push(`an address is accepted under the bad entry ${JSON.stringify(entry)}`);
  for (const probe of [ENTRY, "http://my-addon:8080/*", "http://anything:8080/mcp", "http://127.0.0.1:8080/mcp"]) if (ok(probe, env)) bad.push(`${probe} is accepted under the bad entry ${JSON.stringify(entry)}`);
}
// The deck service's own variable keeps its own rule: an IP literal or a dotted name still works there.
// The deck variable refuses credentials in its address too (its own rule, shared with the list entries).
if (mcpStackUrl({ MINDSTONE_DECKS_MCP_URL: "http://u:p@decks:8080/mcp" }) || ok("http://u:p@decks:8080/mcp", { MINDSTONE_DECKS_MCP_URL: "http://u:p@decks:8080/mcp" })) bad.push("the deck variable takes an address with credentials");
if (!mcpStackUrl({ MINDSTONE_DECKS_MCP_URL: "http://127.0.0.1:8080/mcp" }) || !ok("http://127.0.0.1:8080/mcp", { MINDSTONE_DECKS_MCP_URL: "http://127.0.0.1:8080/mcp" })) bad.push("the deck variable no longer takes an IP literal");
if (!ok("http://decks.internal:8080/mcp", { MINDSTONE_DECKS_MCP_URL: "http://decks.internal:8080/mcp" })) bad.push("the deck variable no longer takes a dotted name");
// No variable, or an empty one: nothing listed, nothing dropped.
for (const env of [{}, { MINDSTONE_STACK_MCP_URLS: "" }]) {
  const parsed = mcpStackUrlList(env);
  if (parsed.addresses.length || parsed.problems.length) bad.push("an unset or empty variable gives " + JSON.stringify(parsed));
}

// A list with good and bad entries is refused whole (#414 review, the PM's ruling): nothing is accepted, and each bad
// entry is reported at its place. A bad entry need not carry credentials: one malformed entry refuses the list.
const mixed = { MINDSTONE_STACK_MCP_URLS: " http://my-addon:8080/mcp ,, http://other-addon:9000/tools,http://*:1/x,  http://10.0.0.5:8080/mcp , HTTP://My-Addon:8080/mcp,http://localhost:9/mcp," };
const parsed = mcpStackUrlList(mixed);
if (parsed.addresses.length) bad.push("kept from a list with bad entries: " + parsed.addresses.map((a) => a.url.href).join(" "));
if (parsed.problems.map((p) => p.index).join(",") !== "2,4,5,8") bad.push("bad places in the mixed list: " + JSON.stringify(parsed.problems));
if (parsed.problems.some((p) => Object.keys(p).join(",") !== "index,reason")) bad.push("a problem carries more than its place and reason: " + JSON.stringify(parsed.problems));
for (const address of ["http://my-addon:8080/mcp", "http://other-addon:9000/tools", "http://localhost:9/mcp", "http://10.0.0.5:8080/mcp", "http://x:1/x"])
  if (ok(address, mixed)) bad.push(`a list with bad entries: ${address} is accepted`);
const oneBad = { MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://10.0.0.5/z" };
if (mcpStackUrlList(oneBad).addresses.length || ok("http://my-addon:8080/mcp", oneBad)) bad.push("one malformed, credential-free entry did not refuse the whole list");
if (!/^MINDSTONE_STACK_MCP_URLS is refused, so no add-on address is accepted until it's fixed: entry 2 \(its host is an IP address/.test(mcpStackUrlListRefusal(oneBad) ?? "")) bad.push("the refusal message: " + mcpStackUrlListRefusal(oneBad));
// The same good entries alone: kept in order, duplicates once, labelled by host.
const good = { MINDSTONE_STACK_MCP_URLS: " http://my-addon:8080/mcp , http://other-addon:9000/tools, HTTP://My-Addon:8080/mcp,http://localhost:9/mcp" };
const goodParsed = mcpStackUrlList(good);
if (goodParsed.addresses.map((a) => a.url.href).join(" ") !== "http://my-addon:8080/mcp http://other-addon:9000/tools http://localhost:9/mcp" || goodParsed.problems.length || mcpStackUrlListRefusal(good) !== undefined) bad.push("kept from the good list: " + JSON.stringify(goodParsed));
if (goodParsed.addresses.map((a) => a.label).join("|") !== "stack MCP service my-addon|stack MCP service other-addon|stack MCP service localhost") bad.push("labels: " + goodParsed.addresses.map((a) => a.label).join("|"));
for (const [address, want] of [["http://my-addon:8080/mcp", true], ["http://other-addon:9000/tools", true], ["http://localhost:9/mcp", true], ["http://other-addon:9000/mcp", false], ["http://my-addon:9000/tools", false], ["http://x:1/x", false]])
  if (ok(address, good) !== want) bad.push(`good list: ${address} is ${want ? "refused" : "accepted"}`);
// The consumer's format: the entries joined by "," with nothing else, appended after what was there.
const appended = { MINDSTONE_STACK_MCP_URLS: "http://other-addon:9000/mcp,http://my-addon:8080/mcp" };
if (!ok("http://other-addon:9000/mcp", appended) || !ok("http://my-addon:8080/mcp", appended) || mcpStackUrlList(appended).problems.length) bad.push("two plainly joined entries are not both accepted");

// The deck service: the same answers with and without the list, and the list merged in after it.
const deckCandidates = ["http://decks:8080/mcp", "HTTP://DECKS:8080/mcp", "http://decks:8080/mcp/", "http://decks:8080/", "http://decks:8080/mcp/x", "http://decks:8081/mcp", "http://decks/mcp", "http://decks2:8080/mcp", "http://decks.evil.example:8080/mcp", "https://decks:8080/mcp", "http://user@decks:8080/mcp", "http://decks:8080/mcp?x=1", "http://decks:8080/mcp#x", "http://127.0.0.1:8080/mcp", "http://sandbox:8080/mcp", "http://decks:8080/MCP", "http://my-addon:8080/mcp", "http://other-addon:9000/mcp", 7, undefined];
const deckOnly = { MINDSTONE_DECKS_MCP_URL: "http://decks:8080/mcp" };
const deckAndList = { ...deckOnly, MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://other-addon:9000/mcp" };
const deckAndBadList = { ...deckOnly, MINDSTONE_STACK_MCP_URLS: ",,*, http://10.0.0.5/x" };
for (const address of deckCandidates) {
  const alone = ok(address, deckOnly);
  if (alone !== (address === "http://decks:8080/mcp" || address === "HTTP://DECKS:8080/mcp")) bad.push(`deck alone: ${String(address)} is ${alone}`);
  if (ok(address, deckAndBadList) !== alone) bad.push(`a bad list changes the deck answer for ${String(address)}`);
  const listed = typeof address === "string" && /^http:\/\/(my|other)-addon/.test(address);
  if (ok(address, deckAndList) !== (alone || listed)) bad.push(`deck with the list: ${String(address)} is ${ok(address, deckAndList)}`);
}
const merged = mcpStackAddresses({ ...deckAndList, MINDSTONE_STACK_MCP_URLS: deckAndList.MINDSTONE_STACK_MCP_URLS + ",http://decks:8080/mcp" });
if (merged.map((a) => `${a.label}=${a.url.href}`).join(" ") !== "deck service=http://decks:8080/mcp stack MCP service my-addon=http://my-addon:8080/mcp stack MCP service other-addon=http://other-addon:9000/mcp") bad.push("merged: " + merged.map((a) => `${a.label}=${a.url.href}`).join(" "));
// The deck service's address in the list alone (no deck variable): accepted as a list entry.
if (!ok("http://decks:8080/mcp", { MINDSTONE_STACK_MCP_URLS: "http://decks:8080/mcp" })) bad.push("the deck address as a list entry is refused");
// The ordinary rule is as it was.
if (!ok("https://mcp.example.com/mcp", deckAndList)) bad.push("an ordinary https address is refused");
if (ok("http://mcp.example.com/mcp", deckAndList)) bad.push("plain http to a public host is accepted");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("list rule checks passed");
NODE

# --- A call to a listed address goes through the stack-address check; the deck label is kept for the deck.
node --input-type=module <<'NODE' || fail "the call path (see above)"
import { mcpListTools } from "./packages/mindstone-core/dist/index.js";
const bad = [];
const stderr = [];
const write = process.stderr.write.bind(process.stderr);
process.stderr.write = (chunk) => { stderr.push(String(chunk)); return true; };
// A listed single-label name that doesn't resolve: refused by the check, with the add-on's label.
process.env.MINDSTONE_STACK_MCP_URLS = "http://mindstone-nothing-404:8080/mcp";
let out = await mcpListTools({ url: "http://mindstone-nothing-404:8080/mcp" }, { timeoutMs: 8000 }).then(() => "listed", (error) => error);
// (The client's error names the check's error, not its words: StackAddressError is the stack fetch's.)
if (out === "listed" || !/StackAddressError/.test(String(out?.message))) bad.push("a listed name that doesn't resolve: " + (out?.message ?? out));
// The same address unlisted is not given the stack check: it takes the ordinary fetch, whose failure says nothing of the stack.
delete process.env.MINDSTONE_STACK_MCP_URLS;
out = await mcpListTools({ url: "http://mindstone-nothing-404:8080/mcp" }, { timeoutMs: 8000 }).then(() => "listed", (error) => error);
if (out === "listed" || /stack MCP service|StackAddressError/.test(String(out?.message))) bad.push("an unlisted address went through the stack fetch: " + (out?.message ?? out));
// The deck service's address, also in the list: still the stack fetch.
process.env.MINDSTONE_DECKS_MCP_URL = "http://mindstone-nothing-404:8080/mcp";
process.env.MINDSTONE_STACK_MCP_URLS = "http://mindstone-nothing-404:8080/mcp";
out = await mcpListTools({ url: "http://mindstone-nothing-404:8080/mcp" }, { timeoutMs: 8000 }).then(() => "listed", (error) => error);
if (!/StackAddressError/.test(String(out?.message))) bad.push("the deck address in the list is not checked: " + (out?.message ?? out));
// A bad list entry naming the address gives it no stack fetch (and the rule refuses it before any call).
delete process.env.MINDSTONE_DECKS_MCP_URL;
process.env.MINDSTONE_STACK_MCP_URLS = "http://mindstone-nothing-404.example:8080/mcp";
out = await mcpListTools({ url: "http://mindstone-nothing-404.example:8080/mcp" }, { timeoutMs: 8000 }).then(() => "listed", (error) => error);
if (/StackAddressError/.test(String(out?.message))) bad.push("a dropped entry still routes through the stack fetch");
process.stderr.write = write;
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("call path checks passed");
NODE

# --- The doctor.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
node --input-type=module <<'NODE' || fail "the doctor (see above)"
import { readFileSync, writeFileSync } from "node:fs";
import { getMindStoneDoctorReport, stackAddressDoctorHosts, mcpStackAddresses } from "./packages/mindstone-core/dist/index.js";
const bad = [];
const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(path, "utf8"));
config.routing = { ...(config.routing ?? {}), mode: "pi-session", defaultAgentId: "default", defaultModel: "openai/gpt-5.1", pi: { agentDir: `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent` } };
writeFileSync(path, JSON.stringify(config));
const run = (env) => getMindStoneDoctorReport({ env: { ...process.env, ...env } }).checks;
// A good list: each entry named, one stack-address check per listed host.
const LIST_OK = "http://localhost:9001/mcp, http://localhost:9002/other,http://mindstone-nothing-404:8080/mcp";
let checks = run({ MINDSTONE_STACK_MCP_URLS: LIST_OK, MINDSTONE_DECKS_MCP_URL: "http://localhost:9003/mcp" });
const find = (id) => checks.find((c) => c.id === id);
const entries = find("stackMcp.entries");
if (entries?.severity !== "info" || entries.detail !== "http://localhost:9001/mcp, http://localhost:9002/other, http://mindstone-nothing-404:8080/mcp") bad.push("the accepted entries: " + JSON.stringify(entries));
const local = find("stackMcp.address.localhost");
if (local?.severity !== "pass" || !/^Stack MCP service localhost address is on the gateway's own network/.test(local.title)) bad.push("the listed localhost: " + JSON.stringify(local));
const missing = find("stackMcp.address.mindstone-nothing-404");
if (missing?.severity !== "warn" || !/doesn't resolve/.test(missing.title)) bad.push("a listed name that doesn't resolve: " + JSON.stringify(missing));
if (checks.filter((c) => c.id.startsWith("stackMcp.address.")).length !== 2) bad.push("not one check per listed host: " + checks.filter((c) => c.id.startsWith("stackMcp.address.")).map((c) => c.id).join(", "));
if (find("decks.address")?.severity !== "pass") bad.push("the deck check changed: " + JSON.stringify(find("decks.address")));
if (find("stackMcp.list") || checks.some((c) => c.id.startsWith("stackMcp.entry."))) bad.push("a good list is reported as refused");
// One bad entry refuses the whole list (#414 review, the PM's ruling): a fail naming each bad entry's place and
// reason, a warning per bad entry, nothing accepted or checked, and nothing of any entry's text, not even its length.
const NOT_SHOWN = "nothing from the list is printed: its commas can cut a credential into pieces, and any of them may be part of a secret";
const REFUSED = "MINDSTONE_STACK_MCP_URLS is refused, so no add-on address is accepted until it's fixed: ";
/**
 * refusedWhole(label, value, want, secrets, hosts): want is { place: reason text }; secrets are strings from the value
 * that must appear nowhere in the report; hosts are names from the value that must never be looked up.
 */
function refusedWhole(label, value, want, secrets, hosts = []) {
  const looked = [];
  const recorder = new Proxy({}, { get: (_target, host) => { looked.push(String(host)); return { ok: true, address: "10.0.0.9" }; } });
  checks = getMindStoneDoctorReport({ env: { ...process.env, MINDSTONE_STACK_MCP_URLS: value }, stackAddressResults: recorder }).checks;
  const stack = checks.filter((c) => c.id.startsWith("stackMcp."));
  const wantIds = ["stackMcp.list", ...Object.keys(want).map((place) => `stackMcp.entry.${place}`)];
  if (JSON.stringify(stack.map((c) => c.id)) !== JSON.stringify(wantIds)) bad.push(`${label}: an accepted, checked or missing entry: ` + JSON.stringify(stack.map((c) => c.id)));
  const list = find("stackMcp.list");
  const wantTitle = REFUSED + Object.entries(want).map(([place, why]) => `entry ${place} (${why})`).join("; ");
  if (list?.severity !== "fail" || list.title !== wantTitle || list.detail !== NOT_SHOWN) bad.push(`${label}: the list's fail: ` + JSON.stringify(list) + " wanted " + wantTitle);
  for (const [place, why] of Object.entries(want)) {
    const c = find(`stackMcp.entry.${place}`);
    if (c?.severity !== "warn" || c.title !== `MINDSTONE_STACK_MCP_URLS entry ${place}: ${why}` || c.detail !== NOT_SHOWN) bad.push(`${label}: entry ${place}: ` + JSON.stringify(c));
  }
  const all = JSON.stringify(checks);
  for (const secret of secrets) if (all.includes(secret)) bad.push(`${label}: "${secret}" is in the doctor's report`);
  for (const host of hosts) if (looked.some((name) => name.toLowerCase() === host.toLowerCase())) bad.push(`${label}: the doctor looked up ${host}: ` + JSON.stringify(looked));
  const listHosts = stackAddressDoctorHosts({ env: { MINDSTONE_STACK_MCP_URLS: value } }).filter((h) => h.label.startsWith("stack MCP service"));
  if (listHosts.length) bad.push(`${label}: the gateway's doctor would resolve ` + JSON.stringify(listHosts));
  if (mcpStackAddresses({ MINDSTONE_STACK_MCP_URLS: value }).length) bad.push(`${label}: an address is accepted`);
}
const CRED = "credentials in the address aren't allowed; use the add-on's bearer secret";
const ABS = "it is not an absolute URL";
const LIT = "it doesn't start with http:// and the host (exactly two slashes)";
refusedWhole("good and bad entries", "http://localhost:9001/mcp, http://localhost:9002/other,http://mindstone-nothing-404:8080/mcp,, http://u:SECRET-PASS-77@my-addon:8080/mcp ,http://10.0.0.5:8080/mcp,http://*:1/x,user:SECRET-PASS-78@my-addon:8080/mcp,http://u:SECRET/PASS-79@my-addon/mcp",
  { 4: "it is empty", 5: CRED, 6: "its host is an IP address, not a stack service name", 7: "it has a wildcard: each entry is one exact address", 8: CRED, 9: ABS }, ["SECRET", "my-addon", "10.0.0.5", "localhost:9001", "mindstone-nothing-404"], ["localhost", "mindstone-nothing-404", "my-addon"]);
// A password with a comma in it, cut in two by the list's split, in every spelling the URL parser reads as userinfo
// (#414 review L1 and the closing pass): no piece is accepted, shown or looked up.
refusedWhole("a password split by a comma", "http://admin:hunter2,more@my-addon:8080/mcp", { 1: ABS, 2: CRED }, ["hunter2", "more@", "admin:"], ["admin", "my-addon"]);
for (const [label, value, want] of [
  ["// with a digits-first password", "http://admin:12,34-pass@my-addon:8080/mcp", { 2: CRED }],
  ["// with a token as the user", "http://ghp_Tok3nPrefixAbc,rest@my-addon:8080/mcp", { 2: CRED }],
  ["http: with no slash", "http:admin:12,34-pass@my-addon:8080/mcp", { 1: LIT, 2: CRED }],
  ["http:/ with one slash", "http:/admin:12,34-pass@my-addon:8080/mcp", { 1: LIT, 2: CRED }],
  ["http: and backslashes", "http:\\\\admin:12,34-pass@my-addon:8080/mcp", { 1: LIT, 2: CRED }],
  ["http:/ and a tab", "http:/\t/admin:12,34-pass@my-addon:8080/mcp", { 1: LIT, 2: CRED }],
  ["backslashes with a token as the user", "http:\\\\ghp_Tok3nPrefixAbc,rest@my-addon:8080/mcp", { 1: LIT, 2: CRED }],
  ["http: with a comma in the user", "http:svc-user,x:pw@my-addon/mcp", { 1: LIT, 2: CRED }],
  // An empty userinfo, which the URL parser drops, ended a credential the comma cut ("12,http:" was the password),
  // and a "//" later in the path must not hide it (#414 review, closing pass).
  ["an empty userinfo after the cut, // in the path", "http://admin:12,http:@my-addon//mcp", { 2: CRED }],
  // Middle pieces the parser reads as "http:<name>" are refused too: an entry is written "http://" and the host.
  ["middle pieces as http:<name>", "http://admin:443,http:s3cr3t-tok3n,HTTP:\t@my-addon/a//b", { 2: LIT, 3: CRED }],
  // A tab or line break after "http://" is dropped by the parser, so "http://<tab>/name" is three slashes.
  ["a tab after http:// and a third slash", "http://\t/my-addon/mcp", { 1: LIT }],
  ["a token as a middle piece", "http://admin:443,http:s3cr3t-tok3n,more@my-addon:8080/mcp", { 2: LIT, 3: CRED }],
]) {
  refusedWhole(label, value, want, ["admin:", "//admin", "34-pass", "Tok3n", "tok3n", "rest@", "svc-user", "x:pw", "my-addon", "s3cr3t"], ["admin", "ghp_tok3nprefixabc", "svc-user", "my-addon", "s3cr3t-tok3n"]);
}
// A malformed entry with no credentials refuses the whole list too (the new behaviour, pinned here).
refusedWhole("one malformed entry beside a good one", "http://my-addon:8080/mcp,http://10.0.0.5/z", { 2: "its host is an IP address, not a stack service name" }, ["my-addon", "10.0.0.5"], ["my-addon", "10.0.0.5"]);
// An "@" in a path is allowed (an aggregator mounts servers at paths like that), and a list of two plain entries is unaffected.
checks = run({ MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/@scope/mcp" });
if (find("stackMcp.entries")?.detail !== "http://my-addon:8080/@scope/mcp" || checks.some((c) => c.id.startsWith("stackMcp.entry."))) bad.push("an @ in a path: " + JSON.stringify(checks.filter((c) => c.id.startsWith("stackMcp."))));
checks = run({ MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://other-addon:9000/mcp" });
if (find("stackMcp.entries")?.detail !== "http://my-addon:8080/mcp, http://other-addon:9000/mcp" || checks.some((c) => c.id.startsWith("stackMcp.entry."))) bad.push("two plain entries: " + JSON.stringify(checks.filter((c) => c.id.startsWith("stackMcp."))));
// A long bad entry: nothing of it either.
refusedWhole("a long bad entry", "ftp://" + "y".repeat(300), { 1: "it is not plain http" }, ["yyyy"]);
// Without the variable: none of these lines.
checks = run({});
if (checks.some((c) => c.id.startsWith("stackMcp."))) bad.push("stackMcp lines without the variable: " + checks.filter((c) => c.id.startsWith("stackMcp.")).map((c) => c.id).join(", "));
// The gateway's own doctor endpoint gets the list's hosts (it passes their results; no child process).
const hosts = stackAddressDoctorHosts({ env: { MINDSTONE_SANDBOX_URL: "http://127.0.0.1:8080", MINDSTONE_DECKS_MCP_URL: "http://decks:8080/mcp", MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://my-addon:9000/x,http://other-addon:1/y" } });
if (JSON.stringify(hosts) !== JSON.stringify([{ host: "127.0.0.1", label: "sandbox" }, { host: "decks", label: "deck service" }, { host: "my-addon", label: "stack MCP service my-addon" }, { host: "other-addon", label: "stack MCP service other-addon" }])) bad.push("doctor hosts: " + JSON.stringify(hosts));
// A refused list adds no host; the deck service's stays.
const refusedHosts = stackAddressDoctorHosts({ env: { MINDSTONE_DECKS_MCP_URL: "http://decks:8080/mcp", MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://10.0.0.5/z" } });
if (refusedHosts.some((h) => h.label.startsWith("stack MCP service")) || !refusedHosts.some((h) => h.host === "decks" && h.label === "deck service")) bad.push("doctor hosts with a refused list: " + JSON.stringify(refusedHosts));
// A result the caller passes is used for a listed host.
checks = getMindStoneDoctorReport({ env: { ...process.env, MINDSTONE_STACK_MCP_URLS: "http://given-addon:8080/mcp" }, stackAddressResults: { "given-addon": { ok: false, off: true, message: "x" } } }).checks;
if (find("stackMcp.address.given-addon")?.severity !== "fail") bad.push("a given off-network result is not used: " + JSON.stringify(find("stackMcp.address.given-addon")));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("doctor checks passed");
NODE

# --- Stub MCP servers: two add-ons, a stand-in for the deck service, and one that redirects.
cat >"${TEMP_RUNTIME}/stub.mjs" <<'JS'
import http from "node:http";
import fs from "node:fs";
const { STUB_PORT, STUB_TOOL, STUB_LOG, STUB_MODE } = process.env;
const log = (entry) => fs.appendFileSync(STUB_LOG, JSON.stringify(entry) + "\n");
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let message = {};
    try { message = JSON.parse(raw || "{}"); } catch {}
    log({ method: req.method, url: req.url, rpc: message.method ?? null, name: message.params?.name ?? null });
    if (STUB_MODE === "redirect" && req.url === "/mcp") { res.writeHead(307, { location: "/landed" }); res.end(); return; }
    if (req.url !== "/mcp" && req.url !== "/landed") { res.writeHead(404); res.end(); return; }
    if (req.method === "DELETE") { res.writeHead(204); res.end(); return; }
    const json = (result, extra = {}) => { res.writeHead(200, { "content-type": "application/json", ...extra }); res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, result })); };
    if (message.method === "initialize") return json({ protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: STUB_TOOL, version: "1" } }, { "mcp-session-id": `s-${STUB_TOOL}` });
    if (message.method === "notifications/initialized") { res.writeHead(202); res.end(); return; }
    if (message.method === "tools/list") return json({ tools: [{ name: STUB_TOOL, description: `The ${STUB_TOOL} tool.`, inputSchema: { type: "object", properties: { text: { type: "string" } } } }] });
    if (message.method === "tools/call") return json({ content: [{ type: "text", text: `${STUB_TOOL} answered: ${message.params?.arguments?.text ?? ""}` }], isError: false });
    res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "no" } }));
  });
}).listen(Number(STUB_PORT), "127.0.0.1");
JS
start_stub() { STUB_PORT="$1" STUB_TOOL="$2" STUB_MODE="$3" STUB_LOG="${TEMP_RUNTIME}/stub-$2.log" node "${TEMP_RUNTIME}/stub.mjs" & PIDS+=("$!"); }
start_stub "${ADDON_A_PORT}" alpha mcp
start_stub "${ADDON_B_PORT}" beta mcp
start_stub "${DECK_PORT}" gamma mcp
start_stub "${REDIRECT_PORT}" delta redirect
for port in "${ADDON_A_PORT}" "${ADDON_B_PORT}" "${DECK_PORT}" "${REDIRECT_PORT}"; do
  for _ in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:${port}/" && break; sleep 0.1; done
done
# The readiness probes are not part of what is checked.
for name in alpha beta gamma delta; do : >"${TEMP_RUNTIME}/stub-${name}.log"; done
ADDON_A="http://localhost:${ADDON_A_PORT}/mcp"
ADDON_B="http://localhost:${ADDON_B_PORT}/mcp"
DECK="http://127.0.0.1:${DECK_PORT}/mcp"
REDIRECT="http://localhost:${REDIRECT_PORT}/mcp"

python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "STACK_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "STACK_SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
ADMIN=(-H "Authorization: Bearer ${STACK_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${STACK_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
patch() { curl -s -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
expect() { [[ "$1" == "$2" ]] || fail "$3: expected $2, got $1: $(head -c 600 "${BODY}")"; }
start_gateway() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  tail -20 "${TEMP_RUNTIME}/gateway.log"; fail "the gateway did not start"
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""; }

# --- Environment only: the value in the config file, or sent through the admin API, does nothing.
python3 - "${ADDON_A}" <<'PY'
import json, os, pathlib, sys
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["MINDSTONE_STACK_MCP_URLS"] = sys.argv[1]
c.setdefault("env", {})["MINDSTONE_STACK_MCP_URLS"] = sys.argv[1]
c["gateway"]["env"] = {"MINDSTONE_STACK_MCP_URLS": sys.argv[1]}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
SMOKE_SKIP_BUILD=1 start_gateway
expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"
expect "$(post /admin/mcp/servers/alpha '{"url":"'"${ADDON_A}"'"}')" 400 "an add-on named only in the config file"
for section in gateway mcp; do
  # Whatever the section does with it (refused, or kept as an unknown key), the gateway never reads it.
  code="$(patch "/admin/config/${section}" '{"MINDSTONE_STACK_MCP_URLS":"'"${ADDON_A}"'","env":{"MINDSTONE_STACK_MCP_URLS":"'"${ADDON_A}"'"}}')"
  echo "PATCH /admin/config/${section} with the variable: ${code}"
done
expect "$(post /admin/mcp/servers/alpha '{"url":"'"${ADDON_A}"'"}')" 400 "an add-on after the variable was sent through the admin API"
[[ "$(cat "${TEMP_RUNTIME}/stub-alpha.log")" == "" ]] || fail "the add-on was reached without the environment naming it"
stop_gateway
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.pop("MINDSTONE_STACK_MCP_URLS", None); c.pop("env", None); c["gateway"].pop("env", None)
for section in ("gateway", "mcp"):
    if isinstance(c.get(section), dict): c[section].pop("MINDSTONE_STACK_MCP_URLS", None); c[section].pop("env", None)
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# --- GET /admin/doctor, as every Console admin sees it, and the startup log, with a list whose passwords have commas
# in them, in three spellings: the whole list is refused (#414 review, the PM's ruling), the bad entries named by place
# and reason only, nothing accepted (not even the good first entry), checked or looked up, and no part of a password
# in the answer or the log. The doctor reports the stack lines on a pi-session gateway, so this run uses one.
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "openai/gpt-5.1", "pi": {"agentDir": os.environ["MINDSTONE_AGENT_RUNTIME_DIR"] + "/pi-agent"}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
MINDSTONE_STACK_MCP_URLS="${ADDON_A},http://admin:hunter2,more@my-addon:8080/mcp,http:/admin:12,34-pass@my-addon:8080/mcp,http:\\\\ghp_Tok3nPrefixAbc,rest@my-addon:8080/mcp" SMOKE_SKIP_BUILD=1 start_gateway
code="$(curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}/admin/doctor")"
expect "${code}" 200 "GET /admin/doctor"
node -e '
const body = require("fs").readFileSync(process.argv[1], "utf8");
const checks = JSON.parse(body).report?.checks ?? [];
const stack = checks.filter((c) => String(c.id).startsWith("stackMcp."));
const CRED = "credentials in the address aren\u0027t allowed; use the add-on\u0027s bearer secret";
const LIT = "it doesn\u0027t start with http:// and the host (exactly two slashes)";
const want = [[2, "it is not an absolute URL"], [3, CRED], [4, LIT], [5, CRED], [6, LIT], [7, CRED]];
const NOT_SHOWN = "nothing from the list is printed: its commas can cut a credential into pieces, and any of them may be part of a secret";
const title = "MINDSTONE_STACK_MCP_URLS is refused, so no add-on address is accepted until it\u0027s fixed: " + want.map(([i, why]) => `entry ${i} (${why})`).join("; ");
const ids = ["stackMcp.list", ...want.map(([i]) => `stackMcp.entry.${i}`)];
const list = stack.find((c) => c.id === "stackMcp.list");
const ok = JSON.stringify(stack.map((c) => c.id)) === JSON.stringify(ids) && list?.severity === "fail" && list.title === title && list.detail === NOT_SHOWN
  && want.every(([i, why]) => { const c = stack.find((x) => x.id === `stackMcp.entry.${i}`); return c?.severity === "warn" && c.title === `MINDSTONE_STACK_MCP_URLS entry ${i}: ${why}` && c.detail === NOT_SHOWN; });
if (!ok) { console.error("the refused list is not reported exactly: " + JSON.stringify(stack)); process.exit(1); }
if (/hunter2|more@|34-pass|Tok3n|tok3n|rest@|admin:|my-addon/.test(JSON.stringify(stack)) || /hunter2|more@|34-pass|Tok3n|tok3n|rest@my-addon|admin:12/.test(body)) { console.error("part of the list is in GET /admin/doctor: " + JSON.stringify(stack)); process.exit(1); }
' "${BODY}" || fail "GET /admin/doctor with a refused list"
grep -qF "[mindstone] ERROR: MINDSTONE_STACK_MCP_URLS is refused, so no add-on address is accepted until it's fixed: entry 2 (it is not an absolute URL); entry 3 (credentials" "${TEMP_RUNTIME}/gateway.log" || { tail -20 "${TEMP_RUNTIME}/gateway.log"; fail "the startup log doesn't say the list is refused, by place and reason"; }
if grep -qE 'hunter2|more@|34-pass|Tok3n|tok3n|rest@my-addon|admin:12' "${TEMP_RUNTIME}/gateway.log"; then fail "part of the list is in the gateway's log"; fi
# The good first entry is refused with the rest: a server at that address can't be added.
expect "$(post /admin/mcp/servers/alpha '{"url":"'"${ADDON_A}"'"}')" 400 "adding the first entry's add-on while the list is refused"
echo "GET /admin/doctor and the startup log: a refused list is named by place and reason, nothing of it shown"
stop_gateway
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# --- Through the gateway with the variable set by its environment.
# A clean list (spaces around entries are trimmed): one bad entry would refuse it all (checked above).
export MINDSTONE_STACK_MCP_URLS=" ${ADDON_A} , ${ADDON_B},${REDIRECT}"
export MINDSTONE_DECKS_MCP_URL="${DECK}"
SMOKE_SKIP_BUILD=1 start_gateway
expect "$(post /admin/mcp/servers/alpha '{"url":"'"${ADDON_A}"'"}')" 200 "adding the first add-on"
expect "$(post /admin/mcp/servers/beta '{"url":"'"${ADDON_B}"'"}')" 200 "adding the second add-on"
expect "$(post /admin/mcp/servers/gamma '{"url":"'"${DECK}"'"}')" 200 "adding the deck service"
expect "$(post /admin/mcp/servers/delta '{"url":"'"${REDIRECT}"'"}')" 200 "adding the listed add-on that redirects"
for near in "http://localhost:${ADDON_A_PORT}/mcp/" "http://localhost:${ADDON_A_PORT}/MCP" "http://localhost:${ADDON_A_PORT}/%6Dcp" "http://localhost:$((ADDON_A_PORT + 10))/mcp" "http://127.0.0.1:${ADDON_A_PORT}/mcp" "https://localhost:${ADDON_A_PORT}/mcp" "http://localhost:${ADDON_A_PORT}/mcp?x=1" "http://u@localhost:${ADDON_A_PORT}/mcp" "http://localhost:${ADDON_A_PORT}/landed" "http://localhost:${DECK_PORT}/mcp" "http://localhost:${REDIRECT_PORT}/landed" "http://*:1/x"; do
  expect "$(post /admin/mcp/servers/near '{"url":"'"${near}"'"}')" 400 "a near-miss or unlisted address (${near})"
done
for server in alpha beta gamma; do
  expect "$(post "/admin/mcp/servers/${server}/discover" '{}')" 200 "listing ${server}'s tools"
  hash="$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const t=(b.tools||[]).find((t)=>t.name===process.argv[2]); if(!t||t.unusable||!t.schemaHash){console.error(JSON.stringify(b).slice(0,600));process.exit(1)} process.stdout.write(t.schemaHash)' "${BODY}" "${server}")" || fail "${server} is not listed as a tool that can be allowed"
  expect "$(post "/admin/mcp/servers/${server}/tools" '{"name":"'"${server}"'","schemaHash":"'"${hash}"'"}')" 200 "allowing ${server}"
done
code="$(post /admin/mcp/servers/delta/discover '{}')"
[[ "${code}" != 200 ]] || fail "a listed add-on that redirects was listed: $(head -c 300 "${BODY}")"
grep -q '"url":"/mcp"' "${TEMP_RUNTIME}/stub-delta.log" || fail "the redirecting add-on was never asked"
if grep -q '"/landed"' "${TEMP_RUNTIME}/stub-delta.log"; then fail "the redirect was followed"; fi
echo "a listed add-on that redirects: ${code}, its target never reached"

# --- An owner turn calls each allowed tool; the address is checked again at the call.
DATA="${TEMP_RUNTIME}/mindstone" node --input-type=module <<'NODE' || fail "the owner-turn calls (see above)"
import { readFileSync } from "node:fs";
import { mcpCallTool } from "./packages/mindstone-core/dist/index.js";
import { mcpExtensionFactory } from "./packages/mindstone-gateway/dist/mcp-extension.js";
const bad = [];
const called = [];
const turn = () => {
  const tools = new Map();
  mcpExtensionFactory({
    paths: { dataDir: process.env.DATA },
    allowPrivateHosts: false,
    readSecret: () => undefined,
    callTool: (target, ...rest) => { called.push(target.url); return mcpCallTool(target, ...rest); },
    storeFile: () => ({ ok: true, line: "" }),
  })({ registerTool: (t) => tools.set(t.label, t) });
  return tools;
};
let tools = turn();
for (const name of ["alpha", "beta", "gamma"]) {
  const tool = tools.get(`${name}: ${name}`);
  if (!tool) { bad.push(`${name} is not registered for an owner turn: ${[...tools.keys()].join(", ")}`); continue; }
  const out = await tool.execute(`c-${name}`, { text: "hello" });
  if (out.details?.error || out.details?.isError || !out.content[0].text.includes(`${name} answered: hello`)) bad.push(`${name}: ` + out.content[0].text.slice(0, 300));
  const log = readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/stub-${name}.log`, "utf8");
  if (!log.includes(`"rpc":"tools/call","name":"${name}"`)) bad.push(`${name}'s server never got the call`);
}
// With the list unset, the add-ons are refused at the call and nothing is sent; the deck service still works.
delete process.env.MINDSTONE_STACK_MCP_URLS;
const before = called.length;
tools = turn();
for (const name of ["alpha", "beta"]) {
  const out = await tools.get(`${name}: ${name}`).execute(`u-${name}`, { text: "again" });
  if (out.details?.error !== "address") bad.push(`with the list unset, ${name} is ` + JSON.stringify(out.details));
}
if (called.length !== before) bad.push("a refused call reached callTool: " + JSON.stringify(called.slice(before)));
const deck = await tools.get("gamma: gamma").execute("u-gamma", { text: "still" });
if (!deck.content[0].text.includes("gamma answered: still")) bad.push("the deck service stopped working without the list: " + deck.content[0].text.slice(0, 200));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: an owner turn calls both add-ons and the deck service; with the list unset the add-ons are refused at the call");
NODE

echo "Stack MCP add-ons smoke test passed."
