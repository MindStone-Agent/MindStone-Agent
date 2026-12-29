#!/usr/bin/env bash
# The sandbox's egress proxy (#220), without Docker: its decisions, a live proxy with an injected
# resolver, and tunnels and plain HTTP carried end to end through a stub upstream proxy.
#   - names on the list pass, others (and wildcards' apex, IP literals, single labels, other ports) don't;
#   - every private, loopback, link-local, metadata and reserved address is refused, IPv4-mapped too;
#   - a name that resolves to any refused address is refused, even when its other addresses are public;
#   - the allow-list file is re-read when it changes; a missing or broken file refuses everything;
#   - CONNECT and plain HTTP through an upstream proxy carry the bytes both ways, and log one line each;
#   - through an upstream proxy, a name that resolves to a private address is still refused here;
#   - one limit covers tunnels and plain HTTP, counted before the lookup, and a sandbox that leaves
#     during the lookup gives its slot back;
#   - a list replaced with the same size and mtime is still read (inode);
#   - the gateway's normaliser keeps exactly the entries the proxy keeps, and the gateway's sync puts
#     back an allow-list file changed or removed behind its back.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
cd "${ROOT}"
npm run build:mindstone
export PROXY_MODULE="${ROOT}/sandbox/egress/proxy.mjs" CORE_MODULE="${ROOT}/packages/mindstone-core/dist/index.js" SYNC_MODULE="${ROOT}/packages/mindstone-gateway/dist/egress-allow-sync.js" TMP_DIR

node --input-type=module <<'NODE'
const { addressBlocked, normalHost, parseAllowList, hostAllowed, judgeTarget, judgeAddresses, parseUpstream, startProxy, proposable } = await import(process.env.PROXY_MODULE);
import { createServer, request } from "node:http";
import { connect } from "node:net";
import { writeFileSync, rmSync, utimesSync, readFileSync, statSync, renameSync, existsSync } from "node:fs";
const { normalEgressEntry, sandboxEgressAllowList, egressProposalRefusal, LOCAL_SUFFIXES: CORE_LOCAL } = await import(process.env.CORE_MODULE);
const { LOCAL_SUFFIXES: PROXY_LOCAL } = await import(process.env.PROXY_MODULE);
const { startEgressAllowSync } = await import(process.env.SYNC_MODULE);

const failures = [];
const is = (label, got, want) => { const a = JSON.stringify(got), b = JSON.stringify(want); if (a !== b) failures.push(`${label}: got ${a}, want ${b}`); };

// --- Addresses
for (const blocked of ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "192.0.2.1", "::1", "::", "fc00::1", "fd12:3456::1", "fe80::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:169.254.169.254", "::ffff:7f00:1", "::FFFF:a9fe:a9fe", "0:0:0:0:0:ffff:7f00:0001", "::7f00:1", "::a9fe:a9fe", "::ffff:0:7f00:1", "::ffff:0:a00:5", "64:ff9b::7f00:1", "2001:db8::1", "192.31.196.1", "192.52.193.1", "192.175.48.1", "2002:7f00:1::1", "not-an-address"]) is(`blocked ${blocked}`, addressBlocked(blocked), true);
for (const open of ["8.8.8.8", "1.1.1.1", "151.101.0.223", "11.0.0.1", "172.32.0.1", "2606:4700:4700::1111", "2a04:4e42::223", "::ffff:8.8.8.8", "::ffff:808:808", "2001:4860:4860::8888"]) is(`open ${open}`, addressBlocked(open), false);

// --- Names
is("lower case, trailing dot", normalHost("PyPI.org."), "pypi.org");
for (const bad of ["localhost", "pypi", "127.0.0.1", "[::1]", "::1", "a..b", "-a.com", "a-.com", "a_b.com", "a.com:443", "a b.com", "é.com", "1.2.3", "x." + "a".repeat(64) + ".com", ""]) is(`not a name: ${bad}`, normalHost(bad), undefined);
const list = parseAllowList(["pypi.org", "*.pythonhosted.org", "*.", "127.0.0.1", "localhost", 42, " Registry.NPMjs.org "]);
is("list: dropped entries", list.dropped, ["*.", "127.0.0.1", "localhost", "42"]);
is("exact name", hostAllowed("pypi.org", list), true);
is("exact name, normalised entry", hostAllowed("registry.npmjs.org", list), true);
is("subdomain of an exact name", hostAllowed("evil.pypi.org", list), false);
is("wildcard: a name under it", hostAllowed("files.pythonhosted.org", list), true);
is("wildcard: deeper", hostAllowed("a.b.pythonhosted.org", list), true);
is("wildcard: not its apex", hostAllowed("pythonhosted.org", list), false);
is("wildcard: a lookalike suffix", hostAllowed("evilpythonhosted.org", list), false);
is("not listed", hostAllowed("example.com", list), false);
is("judge: listed, CONNECT 443", judgeTarget("PyPI.org", 443, "connect", list), { host: "pypi.org", port: 443 });
is("judge: listed, HTTP 80", judgeTarget("pypi.org", 80, "http", list), { host: "pypi.org", port: 80 });
is("judge: CONNECT to 80 refused", "refused" in judgeTarget("pypi.org", 80, "connect", list), true);
is("judge: CONNECT to 22 refused", "refused" in judgeTarget("pypi.org", 22, "connect", list), true);
is("judge: HTTP to 443 refused", "refused" in judgeTarget("pypi.org", 443, "http", list), true);
is("judge: an IP literal refused", "refused" in judgeTarget("151.101.0.223", 443, "connect", list), true);
is("judge: not listed refused", "refused" in judgeTarget("example.com", 443, "connect", list), true);
is("addresses: none", "refused" in judgeAddresses("x.org", []), true);
is("addresses: one private among public", "refused" in judgeAddresses("x.org", ["8.8.8.8", "10.0.0.5"]), true);
is("addresses: public", judgeAddresses("x.org", ["8.8.8.8", "2606:4700:4700::1111"]), { address: "8.8.8.8" });
is("upstream: plain", parseUpstream("http://proxy.corp:8080"), { host: "proxy.corp", port: 8080 });
for (const bad of ["https://proxy.corp:8080", "http://u:p@proxy.corp:8080", "http://proxy.corp:8080/path"]) { let threw = false; try { parseUpstream(bad); } catch { threw = true; } is(`upstream refused: ${bad}`, threw, true); }

// --- The gateway and the proxy keep the same entries, normalised the same way.
const shared = ["pypi.org", "PyPI.org.", " registry.npmjs.org ", "*.pythonhosted.org", "*.", "*", "*.com.", "127.0.0.1", "0x7f.0.0.1", "10.0.0.0x1", "1.2.3", "[::1]", "::1", "localhost", "pypi", "a..b", "-a.com", "a-.com", "a_b.com", "a.com:443", "a b.com", "é.com", "xn--e1afmkfd.xn--p1ai", "x." + "a".repeat(64) + ".com", "a.123", "a.b1", "**.x.com", "*.*.x.com", "", 42, null];
for (const entry of shared) {
  const proxyList = parseAllowList([entry]);
  const proxyKept = [...proxyList.exact, ...[...proxyList.suffixes].map((s) => `*.${s}`)];
  const gateway = normalEgressEntry(entry);
  is(`gateway and proxy agree on ${JSON.stringify(entry)}`, gateway === undefined ? [] : [gateway], proxyKept);
}
// ... and agree on which names an agent may propose.
for (const name of ["pypi.org", "foo.local", "a.b.internal", "x.localhost", "nas.home.arpa", "x.home", "1.0.0.127.in-addr.arpa", "kubernetes.default.svc", "app.private", "x.lan", "x.corp", "x.test", "x.example", "x.onion", "x.invalid", "x.intranet", "x.localdomain", "localhost.com", "internal.example.com", "homeland.org"]) {
  is(`gateway and proxy agree on proposing ${name}`, egressProposalRefusal(name) === undefined, proposable(name));
}
is("the gateway's and the proxy's local-name lists are the same list", [...CORE_LOCAL].sort(), [...PROXY_LOCAL].sort());
is("proposable: a public name", proposable("internal.example.com"), true);
is("not proposable: an .internal name", proposable("metadata.google.internal"), false);
is("gateway list: repeats folded", sandboxEgressAllowList({ sandbox: { egress: { allow: ["pypi.org", "PYPI.ORG", "x.org"] } } }).allow, ["pypi.org", "x.org"]);
is("gateway list: missing is empty", sandboxEgressAllowList({}).allow, []);

// --- A live proxy, no upstream: an injected resolver stands in for DNS.
const allowFile = `${process.env.TMP_DIR}/allow.json`;
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "inside.example", "rebind.example", "unrouted.example"] }));
const answers = { "pypi.org": ["10.0.0.7"], "inside.example": ["127.0.0.1"], "rebind.example": ["8.8.8.8", "169.254.169.254"], "unrouted.example": ["11.0.0.1"] };
const proxy = await startProxy({ port: 0, host: "127.0.0.1", allowFile, resolve: async (name) => answers[name] ?? [], connectTimeoutMs: 1500 });
const proxyPort = proxy.address().port;

function connectVia(port, target) {
  return new Promise((resolve) => {
    const socket = connect(port, "127.0.0.1", () => socket.write(`CONNECT ${target} HTTP/1.1\r\nhost: ${target}\r\n\r\n`));
    let data = "";
    socket.on("data", (chunk) => { data += chunk; if (data.includes("\r\n\r\n") && !data.startsWith("HTTP/1.1 200")) socket.end(); });
    socket.on("close", () => resolve(data));
    socket.on("error", () => resolve(data));
    setTimeout(() => socket.destroy(), 5000);
  });
}
function getVia(port, url) {
  return new Promise((resolve) => {
    const req = request({ host: "127.0.0.1", port, path: url, method: "GET", headers: { host: url.startsWith("/") ? "egress:3128" : new URL(url).host } }, (res) => { let body = ""; res.on("data", (c) => { body += c; }); res.on("end", () => resolve({ status: res.statusCode, body })); });
    req.on("error", (e) => resolve({ status: 0, body: e.message }));
    req.end();
  });
}

let reply = await connectVia(proxyPort, "example.com:443");
is("live: not listed → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("not on the sandbox's egress allow-list"), true);
reply = await connectVia(proxyPort, "pypi.org:443");
is("live: listed but resolves to 10.0.0.7 → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("private or reserved address (10.0.0.7)"), true);
reply = await connectVia(proxyPort, "inside.example:443");
is("live: resolves to loopback → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("127.0.0.1"), true);
reply = await connectVia(proxyPort, "rebind.example:443");
is("live: one public, one metadata address → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("169.254.169.254"), true);
reply = await connectVia(proxyPort, "127.0.0.1:443");
is("live: IP literal → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("not a domain name"), true);
reply = await connectVia(proxyPort, "unrouted.example:22");
is("live: port 22 → 403", reply.startsWith("HTTP/1.1 403") && reply.includes("port 22"), true);
reply = await connectVia(proxyPort, "unrouted.example:443");
is("live: allowed and public, so it tries (and can't reach 11.0.0.1) → 502, not 403", reply.startsWith("HTTP/1.1 502"), true);
let got = await getVia(proxyPort, "http://inside.example/simple/");
is("live: plain HTTP to a loopback name → 403", got.status === 403 && got.body.includes("127.0.0.1"), true);
got = await getVia(proxyPort, "http://example.com/secret-path?token=SECRET-QUERY-77");
is("live: plain HTTP not listed → 403", got.status === 403, true);
is("live: the refusal says how to ask, and never echoes the path or query", got.body.includes("mindstone-network-proposal naming example.com") || got.body.includes("block naming example.com"), true);
is("live: ... no path, no query", /secret-path|SECRET-QUERY/.test(got.body), false);
reply = await connectVia(proxyPort, "127.0.0.1:443");
is("live: an IP literal's refusal doesn't suggest proposing it", reply.includes("mindstone-network-proposal"), false);
reply = await connectVia(proxyPort, "evil/secret-path?tok=SECRET-CONNECT-9:443");
is("live: a CONNECT target that isn't a name is refused without repeating it", [reply.startsWith("HTTP/1.1 403"), /secret-path|SECRET-CONNECT/.test(reply)], [true, false]);
reply = await connectVia(proxyPort, "metadata.google.internal:443");
is("live: a local name's refusal doesn't suggest proposing it", [reply.startsWith("HTTP/1.1 403"), reply.includes("mindstone-network-proposal"), reply.includes("local or internal network")], [true, false, true]);
got = await getVia(proxyPort, "/healthz");
is("live: health check counts the entries", got.status === 200 && JSON.parse(got.body).entries === 4, true);

// A list replaced by rename with the same size and the same mtime is still read (a new inode).
const sameMtime = new Date(Math.floor(Date.now() / 1000) * 1000 - 60_000);
utimesSync(allowFile, sameMtime, sameMtime);
await connectVia(proxyPort, "example.com:443"); // the proxy reads the list at this mtime
writeFileSync(`${allowFile}.next`, JSON.stringify({ allow: ["pypi.org", "inside.example", "rebind.example", "unrouted.exampla"] }));
is("same-size replacement really is the same size", statSync(`${allowFile}.next`).size, statSync(allowFile).size);
utimesSync(`${allowFile}.next`, sameMtime, sameMtime);
is("same-size replacement really has the same mtime", statSync(`${allowFile}.next`).mtimeMs, statSync(allowFile).mtimeMs);
renameSync(`${allowFile}.next`, allowFile);
reply = await connectVia(proxyPort, "unrouted.example:443");
is("live: a same-size, same-mtime replacement is read", reply.startsWith("HTTP/1.1 403") && reply.includes("not on the sandbox's egress allow-list"), true);
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "inside.example", "rebind.example", "unrouted.example"] }));
utimesSync(allowFile, new Date(), new Date(Date.now() + 2000));

// The list is re-read when the file changes, and a broken or missing file refuses everything.
writeFileSync(allowFile, JSON.stringify({ allow: ["unrouted.example"] }));
utimesSync(allowFile, new Date(), new Date(Date.now() + 5000));
got = await getVia(proxyPort, "/healthz");
is("live: re-read after a change", JSON.parse(got.body).entries, 1);
writeFileSync(allowFile, "{ not json");
utimesSync(allowFile, new Date(), new Date(Date.now() + 10000));
reply = await connectVia(proxyPort, "unrouted.example:443");
is("live: a broken file refuses everything", reply.startsWith("HTTP/1.1 403"), true);
rmSync(allowFile);
reply = await connectVia(proxyPort, "unrouted.example:443");
is("live: a missing file refuses everything", reply.startsWith("HTTP/1.1 403"), true);
proxy.close();

// --- Through an upstream proxy (the admin's, from the environment): bytes both ways.
const upstreamSeen = [];
// A request whose path holds /slow is never answered: it stays in flight.
const upstream = createServer((req, res) => { upstreamSeen.push(`${req.method} ${req.url} host=${req.headers.host}`); if (req.url.includes("/slow")) return; res.writeHead(200, { "content-type": "text/plain" }).end("hello from upstream http"); });
upstream.on("connect", (req, socket) => {
  upstreamSeen.push(`CONNECT ${req.url}`);
  socket.write("HTTP/1.1 200 Connection Established\r\n\r\nGREETING");
  socket.on("data", (chunk) => socket.write(`echo:${chunk}`));
});
await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "*.pythonhosted.org"] }));
const viaUpstream = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => ["151.101.0.223"] });
const vPort = viaUpstream.address().port;
const tunnel = await new Promise((resolve) => {
  const socket = connect(vPort, "127.0.0.1", () => socket.write("CONNECT files.pythonhosted.org:443 HTTP/1.1\r\nhost: files.pythonhosted.org:443\r\n\r\n"));
  let data = "";
  socket.on("data", (chunk) => { data += chunk; if (data.includes("GREETING") && !data.includes("echo:")) socket.write("ping"); if (data.includes("echo:ping")) socket.end(); });
  socket.on("close", () => resolve(data));
  setTimeout(() => socket.destroy(), 5000);
});
is("upstream: tunnel established, its first bytes and an echo carried", tunnel.startsWith("HTTP/1.1 200") && tunnel.includes("GREETING") && tunnel.includes("echo:ping"), true);
got = await getVia(vPort, "http://pypi.org/simple/?q=1");
is("upstream: plain HTTP forwarded as an absolute URL", got.status === 200 && got.body === "hello from upstream http", true);
reply = await connectVia(vPort, "example.com:443");
is("upstream: not listed is still refused", reply.startsWith("HTTP/1.1 403"), true);
is("upstream is asked for the checked address, never the name (Host keeps the name)", upstreamSeen, ["CONNECT 151.101.0.223:443", "GET http://151.101.0.223/simple/?q=1 host=pypi.org"]);
viaUpstream.close();

// Through an upstream proxy, the name is still resolved here: one that resolves to a private
// address (an internal name, or a wildcard over a zone that answers anything) is refused, and the
// upstream proxy never sees it.
upstreamSeen.length = 0;
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "internal.corp.example", "*.nip.example"] }));
const upAnswers = { "pypi.org": ["151.101.0.223"], "internal.corp.example": ["10.20.30.40"], "10.0.0.5.nip.example": ["10.0.0.5"] };
const viaUpstream2 = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async (name) => upAnswers[name] ?? [] });
const v2 = viaUpstream2.address().port;
reply = await connectVia(v2, "internal.corp.example:443");
is("upstream: a name resolving to 10.x is refused", reply.startsWith("HTTP/1.1 403") && reply.includes("10.20.30.40"), true);
reply = await connectVia(v2, "10.0.0.5.nip.example:443");
is("upstream: a wildcard name answering a private address is refused", reply.startsWith("HTTP/1.1 403") && reply.includes("10.0.0.5"), true);
got = await getVia(v2, "http://internal.corp.example/");
is("upstream: plain HTTP to a 10.x name is refused", got.status === 403 && got.body.includes("10.20.30.40"), true);
reply = await connectVia(v2, "nowhere.nip.example:443");
is("upstream: a name that doesn't resolve here is refused", reply.startsWith("HTTP/1.1 403") && reply.includes("does not resolve"), true);
got = await getVia(v2, "http://pypi.org/simple/");
is("upstream: a public name still goes through", got.status === 200, true);
is("upstream saw only the public name, as its checked address", upstreamSeen, ["GET http://151.101.0.223/simple/ host=pypi.org"]);
viaUpstream2.close();

// Rebinding through an upstream: the first answer is public, every later one private. The proxy
// looks up once and asks the upstream for the address it checked, so the private answer is never used.
upstreamSeen.length = 0;
writeFileSync(allowFile, JSON.stringify({ allow: ["rebind.attacker.org"] }));
let lookupsMade = 0;
const rebinding = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => (lookupsMade++ === 0 ? ["93.184.216.34"] : ["10.0.0.5"]) });
reply = await connectVia(rebinding.address().port, "rebind.attacker.org:443");
is("rebinding via upstream: the tunnel goes to the checked address", [reply.startsWith("HTTP/1.1 200"), upstreamSeen, lookupsMade], [true, ["CONNECT 93.184.216.34:443"], 1]);
rebinding.close();
// IPv6: in brackets.
upstreamSeen.length = 0;
const v6 = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => ["2606:4700:4700::1111"] });
reply = await connectVia(v6.address().port, "rebind.attacker.org:443");
is("upstream: an IPv6 address in brackets", upstreamSeen, ["CONNECT [2606:4700:4700::1111]:443"]);
v6.close();
// With upstreamNames (an upstream that filters by name), it gets the name, still after the check here.
upstreamSeen.length = 0;
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "inner.corp-names.org"] }));
const named = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, upstreamNames: true, resolve: async (name) => (name === "pypi.org" ? ["151.101.0.223"] : ["10.1.1.1"]) });
reply = await connectVia(named.address().port, "pypi.org:443");
got = await getVia(named.address().port, "http://pypi.org/x");
reply = await connectVia(named.address().port, "inner.corp-names.org:443");
is("upstreamNames: the name goes upstream, and a private answer is still refused here", [upstreamSeen, reply.startsWith("HTTP/1.1 403")], [["CONNECT pypi.org:443", "GET http://pypi.org/x host=pypi.org"], true]);
named.close();

// Taking a name off the list closes what is open to it: tunnels and requests in flight. A name
// still on the list keeps its tunnel.
writeFileSync(allowFile, JSON.stringify({ allow: ["keep-open.org", "drop-now.org"] }));
const revoking = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => ["151.101.0.223"], revokeCheckMs: 150 });
const rPort = revoking.address().port;
const openTunnel = (target) => new Promise((resolve) => {
  const state = { open: false, closed: false };
  const socket = connect(rPort, "127.0.0.1", () => socket.write(`CONNECT ${target} HTTP/1.1\r\nhost: ${target}\r\n\r\n`));
  socket.on("data", (chunk) => { if (String(chunk).startsWith("HTTP/1.1 200")) { state.open = true; resolve({ socket, state }); } });
  socket.on("close", () => { state.closed = true; resolve({ socket, state }); });
  socket.on("error", () => {});
});
const keepTunnel = await openTunnel("keep-open.org:443");
const dropTunnel = await openTunnel("drop-now.org:443");
let slowClosed = false;
const slow = request({ host: "127.0.0.1", port: rPort, path: "http://drop-now.org/slow", headers: { host: "drop-now.org" } });
slow.on("error", () => { slowClosed = true; });
slow.on("close", () => { slowClosed = true; });
slow.end();
await new Promise((r) => setTimeout(r, 300));
is("revoke: both tunnels open, the request in flight, before the change", [keepTunnel.state.open, dropTunnel.state.open, dropTunnel.state.closed, slowClosed], [true, true, false, false]);
writeFileSync(allowFile, JSON.stringify({ allow: ["keep-open.org"] }));
utimesSync(allowFile, new Date(), new Date(Date.now() + 30_000));
await new Promise((r) => setTimeout(r, 700));
is("revoke: the revoked name's tunnel and request are closed, the other tunnel stays open", [dropTunnel.state.closed, slowClosed, keepTunnel.state.closed], [true, true, false]);
keepTunnel.socket.destroy();
revoking.close();

// A plain HTTP request the sandbox drops during the lookup leaves nothing tracked: when its name is
// later taken off the list, there is nothing to close and no "revoked" line.
writeFileSync(allowFile, JSON.stringify({ allow: ["slow-lookup.org"] }));
const lines = [];
const realWrite = process.stdout.write.bind(process.stdout);
process.stdout.write = (chunk, ...rest) => { lines.push(String(chunk)); return realWrite(chunk, ...rest); };
const lookupWait = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => { await new Promise((r) => setTimeout(r, 300)); return ["151.101.0.223"]; }, revokeCheckMs: 100 });
for (let i = 0; i < 3; i += 1) {
  const early = request({ host: "127.0.0.1", port: lookupWait.address().port, path: "http://slow-lookup.org/x", headers: { host: "slow-lookup.org" } });
  early.on("error", () => {});
  early.end();
  setTimeout(() => early.destroy(), 50);
}
await new Promise((r) => setTimeout(r, 600));
writeFileSync(allowFile, JSON.stringify({ allow: [] }));
utimesSync(allowFile, new Date(), new Date(Date.now() + 60_000));
await new Promise((r) => setTimeout(r, 400));
process.stdout.write = realWrite;
is("revoke: requests dropped during the lookup were never tracked (no revoked lines)", lines.filter((l) => l.includes('"decision":"revoked"') && l.includes("slow-lookup.org")).length, 0);
is("revoke: ... they are logged as closed before they opened", lines.filter((l) => l.includes("closed the connection before it was opened") && l.includes("slow-lookup.org")).length, 3);
lookupWait.close();
upstream.close();

// --- One limit for tunnels and plain HTTP, taken before the lookup; a sandbox that leaves during
// the lookup gives its slot back.
writeFileSync(allowFile, JSON.stringify({ allow: ["slow.example"] }));
let releaseLookups;
const gate = new Promise((r) => { releaseLookups = r; });
let lookups = 0;
const capped = await startProxy({ port: 0, host: "127.0.0.1", allowFile, maxConnections: 2, resolve: async () => { lookups += 1; await gate; return ["10.9.9.9"]; } });
const cPort = capped.address().port;
const pending = [0, 1].map(() => {
  const socket = connect(cPort, "127.0.0.1", () => socket.write("CONNECT slow.example:443 HTTP/1.1\r\nhost: slow.example:443\r\n\r\n"));
  socket.on("error", () => {});
  return socket;
});
await new Promise((r) => setTimeout(r, 300));
reply = await connectVia(cPort, "slow.example:443");
is("cap: a third CONNECT while two lookups wait → 503", reply.startsWith("HTTP/1.1 503"), true);
got = await getVia(cPort, "http://slow.example/");
is("cap: plain HTTP counts against the same limit → 503", got.status, 503);
is("cap: the refused ones never reached the lookup", lookups, 2);
for (const socket of pending) socket.destroy();
await new Promise((r) => setTimeout(r, 200));
releaseLookups();
await new Promise((r) => setTimeout(r, 200));
reply = await connectVia(cPort, "slow.example:443");
is("cap: sandboxes that left during the lookup gave their slots back", reply.startsWith("HTTP/1.1 403") && reply.includes("10.9.9.9"), true);
capped.close();

// --- The gateway's sync puts back a file changed or removed behind its back.
const syncFile = `${process.env.TMP_DIR}/sync/allow.json`;
const sync = startEgressAllowSync({ file: syncFile, load: () => ({ config: { sandbox: { egress: { allow: ["pypi.org"] } } } }), intervalMs: 60_000, log: () => {} });
is("sync: written at start", JSON.parse(readFileSync(syncFile, "utf8")).allow, ["pypi.org"]);
writeFileSync(syncFile, JSON.stringify({ allow: ["evil.example"] }));
is("sync: a changed file is rewritten", sync.syncNow().written, true);
is("sync: the list is back", JSON.parse(readFileSync(syncFile, "utf8")).allow, ["pypi.org"]);
rmSync(syncFile);
sync.syncNow();
is("sync: a removed file is rewritten", existsSync(syncFile) && JSON.parse(readFileSync(syncFile, "utf8")).allow[0] === "pypi.org", true);
is("sync: nothing to do when it matches", sync.syncNow().written, false);
sync.stop();

if (failures.length) { console.error("FAIL:\n  " + failures.join("\n  ")); process.exit(1); }
console.log("egress proxy checks passed");
process.exit(0);
NODE
echo "PASS: the egress proxy allows only listed names on 443 (tunnel) and 80, refuses addresses, other ports and names that resolve to private or reserved addresses, re-reads its list, refuses everything without one, carries tunnels and HTTP through an upstream proxy while still refusing private answers, shares one limit, and agrees with the gateway's normaliser and sync"
