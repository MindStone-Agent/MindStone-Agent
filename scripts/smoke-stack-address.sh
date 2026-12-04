#!/usr/bin/env bash
# Stack-address smoke: the gateway connects to a stack service (the sandbox, the deck service) only on
# a network it is attached to, at the address that check resolved (core security/stack-address.ts).
#   - the subnet rule: IPv4, IPv6, IPv4-mapped, prefix from cidr or netmask, no /0
#   - the check with a stand-in resolver: on the network, off it, a mixed answer, no answer
#   - the fetch, against a real HTTP server on this machine: it connects to the checked address and
#     nothing else (a name no DNS knows works when the check resolves it), the Host header is the
#     name, bodies go out and answers stream, a stop ends the answer, a redirect is an error, an
#     off-network answer is refused with nothing sent, and a resolution that flips is refused on the
#     request that sees it
#   - the MCP client uses it for exactly MINDSTONE_DECKS_MCP_URL, and the sandbox client by default
#   - the doctor: sandbox.address and decks.address, on the network, off it, not resolving
# Binds base+98 and base+99. Serialize per smoke protocol.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export STACK_PORT="$((SMOKE_PORT_BASE + 98))"
export STACK_PORT_2="$((SMOKE_PORT_BASE + 99))"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-stack-address.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT
cd "${ROOT}"
echo "== Stack-address smoke test =="
npm run build:mindstone >"${TMP_DIR}/build.log" 2>&1 || { cat "${TMP_DIR}/build.log"; echo "FAIL: the build"; exit 2; }

node --input-type=module <<'NODE'
import http from "node:http";
import { addressOnAttachedNetwork, checkStackAddress, createStackFetch, StackAddressError } from "./packages/mindstone-core/dist/index.js";
const bad = [];
const ok = (cond, label) => { if (!cond) bad.push(label); };

// --- The subnet rule.
const ifaces = [
  { address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", cidr: "127.0.0.1/8" },
  { address: "172.20.0.4", netmask: "255.255.0.0", family: "IPv4", cidr: "172.20.0.4/16" },
  { address: "fd00:1::4", netmask: "ffff:ffff:ffff:ffff::", family: "IPv6", cidr: "fd00:1::4/64" },
  { address: "10.9.8.7", netmask: "255.255.255.0", family: "IPv4", cidr: null },
  { address: "0.0.0.0", netmask: "0.0.0.0", family: "IPv4", cidr: "0.0.0.0/0" },
];
for (const [address, want] of [
  ["172.20.0.9", true], ["172.20.255.254", true], ["172.21.0.9", false], ["192.168.1.20", false], ["203.0.113.5", false],
  ["127.0.0.1", true], ["fd00:1::abcd", true], ["fd00:2::1", false], ["::ffff:172.20.0.9", true], ["::ffff:192.168.1.20", false],
  ["10.9.8.200", true], ["10.9.9.1", false], ["[fd00:1::5]", true], ["not-an-ip", false], ["", false],
  ["::ffff:ac14:9", true], ["0:0:0:0:0:ffff:172.20.0.9", true], ["::ffff:c0a8:114", false],
]) ok(addressOnAttachedNetwork(address, ifaces) === want, `subnet rule: ${address} should be ${want ? "on" : "off"} an attached network`);
ok(!addressOnAttachedNetwork("8.8.8.8", [{ address: "0.0.0.0", netmask: "0.0.0.0", family: "IPv4", cidr: "0.0.0.0/0" }]), "a /0 interface does not make every address attached");

// Only the stack's own networks: not the default route's network, not the gateway's own address, nor a
// subnet's network, broadcast or gateway (host) address, and loopback only outside a container.
const { systemSurroundings } = await import("./packages/mindstone-core/dist/index.js");
const stack = [
  { name: "lo", address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", cidr: "127.0.0.1/8", internal: true },
  { name: "eth0", address: "172.18.0.3", netmask: "255.255.0.0", family: "IPv4", cidr: "172.18.0.3/16" },
  { name: "eth1", address: "172.20.0.4", netmask: "255.255.0.0", family: "IPv4", cidr: "172.20.0.4/16" },
  { name: "eth1", address: "fd00:1::4", netmask: "ffff:ffff:ffff:ffff::", family: "IPv6", cidr: "fd00:1::4/64" },
];
const inStack = { defaultRouteInterfaces: ["eth0"], inContainer: true };
for (const [address, want, why] of [
  ["172.20.0.9", true, "a service on the stack's own network"], ["fd00:1::9", true, "the same over IPv6"],
  ["172.18.0.5", false, "a container on the default route's network"], ["172.20.0.1", false, "the network's gateway (the host)"],
  ["172.20.0.0", false, "the network address"], ["172.20.255.255", false, "the broadcast address"], ["172.20.0.4", false, "the gateway's own address"],
  ["fd00:1::1", false, "the IPv6 network's gateway"], ["fd00:1::", false, "the IPv6 network address"], ["127.0.0.1", false, "loopback in a container"],
]) ok(addressOnAttachedNetwork(address, stack, inStack) === want, `in the stack, ${why} (${address}) should be ${want ? "allowed" : "refused"}`);
ok(addressOnAttachedNetwork("127.0.0.1", stack, { defaultRouteInterfaces: ["eth0"], inContainer: false }), "loopback outside a container is allowed");
// The default routes, read from Linux's tables.
const tables = {
  "/proc/net/route": "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\neth0\t00000000\t010012AC\t0003\t0\t0\t0\t00000000\t0\t0\t0\neth1\t000014AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n",
  "/proc/net/ipv6_route": "00000000000000000000000000000000 00 00000000000000000000000000000000 00 fd000000000000000000000000000001 00000400 00000001 00000000 00000003 eth2\n",
};
const read = systemSurroundings((path) => { if (!(path in tables)) throw new Error("no"); return tables[path]; }, (path) => path === "/.dockerenv");
ok(JSON.stringify(read) === JSON.stringify({ defaultRouteInterfaces: ["eth0", "eth2"], inContainer: true }), "default routes and the container marker: " + JSON.stringify(read));

// --- The check, with a stand-in resolver.
const logs = [];
const opts = (resolve) => ({ label: "sandbox", resolve, interfaces: () => ifaces, log: (line) => logs.push(line) });
const answer = (...addresses) => async () => addresses.map((address) => ({ address, family: address.includes(":") ? 6 : 4 }));
ok((await checkStackAddress("sandbox", opts(answer("172.20.0.9")))).address === "172.20.0.9", "an on-network answer is the address used");
for (const [label, resolver] of [["off the network", answer("192.168.1.20")], ["mixed", answer("172.20.0.9", "192.168.1.20")]]) {
  try { await checkStackAddress("sandbox", opts(resolver)); bad.push(`an answer ${label} was accepted`); }
  catch (error) { ok(error instanceof StackAddressError && /resolves off the stack network: refusing/.test(error.message), `an answer ${label}: ${error.message}`); }
}
ok(logs.length === 2 && logs.every((line) => line.includes("sandbox address resolves off the stack network: refusing")), "each refusal is one log line: " + JSON.stringify(logs));
try { await checkStackAddress("sandbox", opts(async () => { throw Object.assign(new Error("x"), { code: "ENOTFOUND" }); })); bad.push("a name that doesn't resolve was accepted"); }
catch (error) { ok(/doesn't resolve \(ENOTFOUND\)/.test(error.message), "no answer: " + error.message); }
try { await checkStackAddress("sandbox", opts(answer())); bad.push("an empty answer was accepted"); } catch { /* refused */ }
try { await checkStackAddress("192.168.1.20", opts(answer("172.20.0.9"))); bad.push("an off-network IP literal was accepted"); } catch { /* refused */ }

// --- The fetch, against a real server on this machine.
const port = Number(process.env.STACK_PORT);
let connections = 0, seenHosts = [], seenBodies = [];
const server = http.createServer((req, res) => {
  seenHosts.push(req.headers.host);
  let body = ""; req.on("data", (c) => { body += c; }); req.on("end", () => {
    seenBodies.push(body);
    if (req.url === "/redirect") { res.writeHead(302, { location: "http://example.com/" }); res.end(); return; }
    if (req.url === "/slow") { res.writeHead(200); res.write("first\n"); const t = setInterval(() => res.write("tick\n"), 100); res.on("close", () => clearInterval(t)); return; }
    res.writeHead(200, { "content-type": "text/plain", "x-two": ["a", "b"] }); res.end("hello " + body);
  });
});
server.on("connection", () => { connections += 1; });
await new Promise((r) => server.listen(port, "127.0.0.1", r));
const local = [{ address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", cidr: "127.0.0.1/8" }];
// A name no DNS knows: only the check's own resolution can make it work.
const name = "mindstone-sandbox.invalid";
let lookups = 0;
const stackFetch = createStackFetch({ label: "sandbox", resolve: async () => { lookups += 1; return [{ address: "127.0.0.1", family: 4 }]; }, interfaces: () => local, log: () => {} });
let response;
try {
  response = await stackFetch(`http://${name}:${port}/echo`, { method: "POST", body: JSON.stringify({ a: 1 }), headers: { "content-type": "application/json" } });
} catch (error) {
  console.error(`the connection did not go to the checked address (the name was looked up again): ${error.code ?? error}`);
  process.exit(1);
}
ok(response.status === 200 && (await response.text()) === 'hello {"a":1}', "a POST through the check gets its answer");
ok(seenHosts.at(-1) === `${name}:${port}`, "the Host header is the service's name: " + seenHosts.at(-1));
ok(response.headers.get("x-two") === "a, b", "repeated headers come through");
ok(lookups === 1, "one resolution per request, by the check: " + lookups);
// A stop mid-answer ends the stream.
const controller = new AbortController();
response = await stackFetch(`http://${name}:${port}/slow`, { signal: controller.signal });
const reader = response.body.getReader();
const first = new TextDecoder().decode((await reader.read()).value);
controller.abort();
let ended = false;
try { for (let i = 0; i < 50; i += 1) { const { done } = await reader.read(); if (done) { ended = true; break; } } } catch { ended = true; }
ok(first.startsWith("first") && ended, "a stop ends the answer's stream");
// A redirect with redirect: "error" is an error.
try { await stackFetch(`http://${name}:${port}/redirect`, { redirect: "error" }); bad.push("a redirect was not an error"); } catch (error) { ok(error instanceof TypeError, "a redirect: " + error); }
// Off the network: refused, and nothing is sent.
const before = connections;
const offFetch = createStackFetch({ label: "sandbox", resolve: answer("203.0.113.9"), interfaces: () => local, log: () => {} });
try { await offFetch(`http://${name}:${port}/echo`); bad.push("an off-network answer was fetched"); }
catch (error) { ok(error instanceof StackAddressError, "off the network: " + error); }
ok(connections === before, "an off-network answer opens no connection");
// A resolution that flips: the request that sees the new answer is refused; the earlier one went to the checked address.
let flips = 0;
const flipFetch = createStackFetch({ label: "sandbox", resolve: async () => (flips++ === 0 ? [{ address: "127.0.0.1", family: 4 }] : [{ address: "203.0.113.9", family: 4 }]), interfaces: () => local, log: () => {} });
response = await flipFetch(`http://${name}:${port}/echo`, { method: "POST", body: "one" });
ok(response.status === 200 && (await response.text()) === "hello one", "the first request, on the network, gets through");
const beforeFlip = connections;
try { await flipFetch(`http://${name}:${port}/echo`, { method: "POST", body: "two" }); bad.push("the request after the flip was fetched"); }
catch (error) { ok(error instanceof StackAddressError, "after the flip: " + error); }
ok(connections === beforeFlip && !seenBodies.includes("two"), "after the flip nothing is sent");
// Status lines a Response can't carry are that call's error; the process carries on.
const net = await import("node:net");
const { getEventListeners } = await import("node:events");
const raw = net.createServer((socket) => socket.once("data", (chunk) => {
  const path = String(chunk).split(" ")[1];
  const line = { "/s205": "HTTP/1.1 205 Reset Content", "/s600": "HTTP/1.1 600 Odd", "/s101": "HTTP/1.1 101 Switching", "/ctl": "HTTP/1.1 200 O\x01K" }[path] ?? "HTTP/1.1 204 No Content";
  socket.end(`${line}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n`);
}));
await new Promise((r) => raw.listen(0, "127.0.0.1", r));
const rawUrl = (path) => `http://${name}:${raw.address().port}${path}`;
response = await stackFetch(rawUrl("/s205")); ok(response.status === 205, "a 205 is an answer with no body");
for (const path of ["/s600", "/s101"]) {
  const outcome = await stackFetch(rawUrl(path)).then((r) => "answered " + r.status, (error) => error);
  ok(outcome instanceof TypeError, `${path}: an odd status is this call's error: ` + outcome);
}
response = await stackFetch(rawUrl("/ctl")); ok(response.status === 200, "a control character in the reason phrase doesn't break the answer");
// Body-less answers leave no stop listener behind.
const shared = new AbortController();
for (let i = 0; i < 30; i += 1) await stackFetch(rawUrl("/none"), { signal: shared.signal });
await new Promise((r) => setTimeout(r, 200));
ok(getEventListeners(shared.signal, "abort").length === 0, "body-less answers leave stop listeners: " + getEventListeners(shared.signal, "abort").length);
raw.close();
// localhost: both families resolve, the service listens on IPv4 only; the IPv4 address is used.
const both = createStackFetch({ label: "sandbox", resolve: async () => [{ address: "::1", family: 6 }, { address: "127.0.0.1", family: 4 }], interfaces: () => [...local, { address: "::1", netmask: "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", family: "IPv6", cidr: "::1/128" }], log: () => {} });
response = await both(`http://localhost:${port}/echo`, { method: "POST", body: "lh" }).catch((error) => error);
ok(response?.status === 200, "localhost (::1 and 127.0.0.1) reaches an IPv4-only service: " + (response?.status ?? response));
// A service on IPv6 only, the name answering IPv4 first: the second address is tried.
const v6 = http.createServer((req, res) => { res.writeHead(200); res.end("v6"); });
const v6ok = await new Promise((resolve) => { v6.once("error", () => resolve(false)); v6.listen(0, "::1", () => resolve(true)); });
if (v6ok) {
  const v6fetch = createStackFetch({ label: "sandbox", resolve: async () => [{ address: "127.0.0.1", family: 4 }, { address: "::1", family: 6 }], interfaces: () => [...local, { address: "::1", netmask: "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", family: "IPv6", cidr: "::1/128" }], log: () => {} });
  const v6answer = await v6fetch(`http://${name}:${v6.address().port}/`).then((r) => r.text(), (error) => error);
  ok(v6answer === "v6", "a service only on IPv6 is reached through the second checked address: " + v6answer);
  v6.close();
} else console.log("note: no IPv6 loopback here; the second-address check is skipped");
// A stop while the name is still being looked up ends the call at once.
const hang = createStackFetch({ label: "sandbox", resolve: () => new Promise(() => {}), interfaces: () => local, log: () => {} });
const stopper = new AbortController();
const started = Date.now();
setTimeout(() => stopper.abort(), 100);
// Raced against a timer: a call the stop doesn't end would otherwise hang this smoke.
const stopped = await Promise.race([
  hang(`http://${name}:${port}/`, { signal: stopper.signal }).then(() => "answered", (error) => error),
  new Promise((resolve) => setTimeout(() => resolve("still pending after 3 s"), 3000)),
]);
ok(stopped !== "answered" && stopped !== "still pending after 3 s" && Date.now() - started < 1500, "a stop during the lookup ends the call: " + (stopped === "still pending after 3 s" ? stopped : (Date.now() - started) + " ms"));
// Plain http only.
try { await stackFetch(`https://${name}:${port}/`); bad.push("https was accepted"); } catch (error) { ok(error instanceof StackAddressError, "https: " + error); }
server.close();
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: subnet rule, check, and the pinned fetch");
NODE

# --- The MCP client (exactly MINDSTONE_DECKS_MCP_URL) and the sandbox client go through the check.
node --input-type=module <<'NODE'
import http from "node:http";
import { mcpListTools } from "./packages/mindstone-core/dist/index.js";
import { createSandboxOperations } from "./packages/mindstone-gateway/dist/sandbox-tools.js";
const bad = [];
const port = Number(process.env.STACK_PORT_2);
let hits = 0;
const server = http.createServer((req, res) => {
  hits += 1;
  let body = ""; req.on("data", (c) => { body += c; }); req.on("end", () => {
    const message = body ? JSON.parse(body) : {};
    res.writeHead(200, { "content-type": "application/json" });
    if (message.method === "initialize") res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "s", version: "0" } } }));
    else if (message.method === "tools/list") res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { tools: [] } }));
    else res.end(JSON.stringify({ ok: true }));
  });
});
await new Promise((r) => server.listen(port, "127.0.0.1", r));
const stderr = [];
const write = process.stderr.write.bind(process.stderr);
process.stderr.write = (chunk, ...rest) => { stderr.push(String(chunk)); return true; };
// The stack address on this machine (loopback is attached): allowed.
process.env.MINDSTONE_DECKS_MCP_URL = `http://127.0.0.1:${port}/mcp`;
const tools = await mcpListTools({ url: `http://127.0.0.1:${port}/mcp` }).catch((error) => error);
if (!Array.isArray(tools?.tools ?? tools)) bad.push("the stack MCP address on an attached network was refused: " + (tools?.message ?? JSON.stringify(tools)));
// The stack address off every attached network: refused, with the check's reason, and nothing sent.
process.env.MINDSTONE_DECKS_MCP_URL = "http://203.0.113.9:8080/mcp";
const before = hits;
const refused = await mcpListTools({ url: "http://203.0.113.9:8080/mcp" }, { timeoutMs: 5000 }).then(() => "listed", (error) => error);
if (refused === "listed" || !/StackAddressError/.test(String(refused?.message))) bad.push("the stack MCP address off the network: " + (refused?.message ?? refused));
if (!stderr.some((line) => line.includes("deck service address resolves off the stack network: refusing"))) bad.push("the MCP refusal wrote no log line");
// The sandbox client, by default.
const ops = createSandboxOperations({ url: "http://203.0.113.9:8080", token: "t".repeat(64) });
const sandboxRefused = await ops.read.readFile("/workspace/x").then(() => "read", (error) => error);
if (sandboxRefused === "read" || !/resolves off the stack network: refusing/.test(String(sandboxRefused?.message))) bad.push("the sandbox client off the network: " + (sandboxRefused?.message ?? sandboxRefused));
if (!stderr.some((line) => line.includes("sandbox address resolves off the stack network: refusing"))) bad.push("the sandbox refusal wrote no log line");
if (hits !== before) bad.push("a refused call reached a server");
process.stderr.write = write;
server.close();
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: the MCP client (stack address) and the sandbox client go through the check");
NODE

# --- The doctor: sandbox.address and decks.address.
export MINDSTONE_AGENT_RUNTIME_DIR="${TMP_DIR}/runtime"
./scripts/init-runtime.sh >/dev/null
node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from "node:fs";
import { getMindStoneDoctorReport } from "./packages/mindstone-core/dist/index.js";
const bad = [];
const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(path, "utf8"));
// The sandbox and MCP tools are pi-session features; the doctor checks their addresses there.
config.routing = { ...(config.routing ?? {}), mode: "pi-session", defaultAgentId: "default", defaultModel: "openai/gpt-5.1", pi: { agentDir: `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent` } };
config.sandbox = { enabled: true };
writeFileSync(path, JSON.stringify(config));
const run = (env) => getMindStoneDoctorReport({ env: { ...process.env, MINDSTONE_SANDBOX_TOKEN_FILE: "", ...env } }).checks;
const find = (checks, id) => checks.find((c) => c.id === id);
let checks = run({ MINDSTONE_SANDBOX_URL: "http://127.0.0.1:8080", MINDSTONE_DECKS_MCP_URL: "http://127.0.0.1:8081/mcp" });
if (find(checks, "sandbox.address")?.severity !== "pass") bad.push("sandbox on loopback: " + JSON.stringify(find(checks, "sandbox.address")));
if (find(checks, "decks.address")?.severity !== "pass") bad.push("deck service on loopback: " + JSON.stringify(find(checks, "decks.address")));
checks = run({ MINDSTONE_SANDBOX_URL: "http://203.0.113.9:8080", MINDSTONE_DECKS_MCP_URL: "http://203.0.113.9:8080/mcp" });
for (const id of ["sandbox.address", "decks.address"]) {
  const c = find(checks, id);
  if (c?.severity !== "fail" || !/resolves off the stack network: refusing/.test(c.title)) bad.push(`${id} off the network: ` + JSON.stringify(c));
}
checks = run({ MINDSTONE_SANDBOX_URL: "http://mindstone-nothing.invalid:8080" });
const missing = find(checks, "sandbox.address");
if (missing?.severity !== "warn" || !/doesn't resolve/.test(missing.title)) bad.push("a sandbox name that doesn't resolve: " + JSON.stringify(missing));
if (find(checks, "decks.address")) bad.push("decks.address appears without MINDSTONE_DECKS_MCP_URL");
// Results the caller already has are used as they are (the gateway's endpoint): no child process.
const given = getMindStoneDoctorReport({ env: { ...process.env, MINDSTONE_SANDBOX_TOKEN_FILE: "", MINDSTONE_SANDBOX_URL: "http://given-host.invalid:8080" }, stackAddressResults: { "given-host.invalid": { ok: false, off: true, message: "x" } } }).checks;
if (find(given, "sandbox.address")?.severity !== "fail") bad.push("a given off-network result is not used: " + JSON.stringify(find(given, "sandbox.address")));
const { stackAddressDoctorResult, stackAddressDoctorHosts } = await import("./packages/mindstone-core/dist/index.js");
const hosts = stackAddressDoctorHosts({ env: { MINDSTONE_SANDBOX_URL: "http://127.0.0.1:8080", MINDSTONE_DECKS_MCP_URL: "http://203.0.113.9:8080/mcp" } });
const results = Object.fromEntries(await Promise.all(hosts.map(async ({ host, label }) => [host, await stackAddressDoctorResult(host, label)])));
if (!results["127.0.0.1"]?.ok || !results["203.0.113.9"]?.off) bad.push("the async results: " + JSON.stringify(results));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: the doctor's sandbox.address and decks.address lines");
NODE

echo "Stack-address smoke test passed."
