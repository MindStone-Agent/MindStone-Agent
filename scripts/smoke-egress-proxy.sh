#!/usr/bin/env bash
# The sandbox's egress proxy (#220), without Docker: its decisions, a live proxy with an injected
# resolver, and tunnels and plain HTTP carried end to end through a stub upstream proxy.
#   - names on the list pass, others (and wildcards' apex, IP literals, single labels, other ports) don't;
#   - every private, loopback, link-local, metadata and reserved address is refused, IPv4-mapped too;
#   - a name that resolves to any refused address is refused, even when its other addresses are public;
#   - the allow-list file is re-read when it changes; a missing or broken file refuses everything;
#   - CONNECT and plain HTTP through an upstream proxy carry the bytes both ways, and log one line each.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
export PROXY_MODULE="${ROOT}/sandbox/egress/proxy.mjs" TMP_DIR

node --input-type=module <<'NODE'
const { addressBlocked, normalHost, parseAllowList, hostAllowed, judgeTarget, judgeAddresses, parseUpstream, startProxy } = await import(process.env.PROXY_MODULE);
import { createServer, request } from "node:http";
import { connect } from "node:net";
import { writeFileSync, rmSync, utimesSync } from "node:fs";

const failures = [];
const is = (label, got, want) => { const a = JSON.stringify(got), b = JSON.stringify(want); if (a !== b) failures.push(`${label}: got ${a}, want ${b}`); };

// --- Addresses
for (const blocked of ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "192.0.2.1", "::1", "::", "fc00::1", "fd12:3456::1", "fe80::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:169.254.169.254", "::ffff:7f00:1", "::FFFF:a9fe:a9fe", "0:0:0:0:0:ffff:7f00:0001", "64:ff9b::7f00:1", "2001:db8::1", "2002:7f00:1::1", "not-an-address"]) is(`blocked ${blocked}`, addressBlocked(blocked), true);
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
got = await getVia(proxyPort, "http://example.com/");
is("live: plain HTTP not listed → 403", got.status === 403, true);
got = await getVia(proxyPort, "/healthz");
is("live: health check counts the entries", got.status === 200 && JSON.parse(got.body).entries === 4, true);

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
const upstream = createServer((req, res) => { upstreamSeen.push(`${req.method} ${req.url} host=${req.headers.host}`); res.writeHead(200, { "content-type": "text/plain" }).end("hello from upstream http"); });
upstream.on("connect", (req, socket) => {
  upstreamSeen.push(`CONNECT ${req.url}`);
  socket.write("HTTP/1.1 200 Connection Established\r\n\r\nGREETING");
  socket.on("data", (chunk) => socket.write(`echo:${chunk}`));
});
await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
writeFileSync(allowFile, JSON.stringify({ allow: ["pypi.org", "*.pythonhosted.org"] }));
const viaUpstream = await startProxy({ port: 0, host: "127.0.0.1", allowFile, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => { throw new Error("no local DNS with an upstream"); } });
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
is("upstream saw exactly the allowed requests", upstreamSeen, ["CONNECT files.pythonhosted.org:443", "GET http://pypi.org/simple/?q=1 host=pypi.org"]);
viaUpstream.close(); upstream.close();

if (failures.length) { console.error("FAIL:\n  " + failures.join("\n  ")); process.exit(1); }
console.log("egress proxy checks passed");
process.exit(0);
NODE
echo "PASS: the egress proxy allows only listed names on 443 (tunnel) and 80, refuses addresses, other ports and names that resolve to private or reserved addresses, re-reads its list, refuses everything without one, and carries tunnels and HTTP through an upstream proxy"
