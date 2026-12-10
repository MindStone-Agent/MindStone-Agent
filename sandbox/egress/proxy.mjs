// MindStone sandbox egress proxy (#220): the sandbox's only way out. An HTTP proxy for HTTPS
// tunnels (CONNECT to port 443) and plain HTTP (port 80) to the domains on an allow-list the
// gateway writes from `sandbox.egress.allow`. Everything else is refused: names not on the list,
// IP literals, other ports, and any name that resolves to a private, loopback, link-local or
// otherwise reserved address (the stack's own containers, the host, cloud metadata). The proxy
// resolves each name itself and connects to the address it checked, so an answer that changes
// between the check and the connection can't move it. Every decision is one JSON line on stdout.
//
// Where it sits (deploy/docker/compose.yml): on the stack's internal `sandbox` network, where the
// sandbox reaches it, and on the `egress` network, which has a route out. The sandbox stays on the
// internal network only. The allow-list file is on a volume only the gateway writes; the sandbox
// doesn't mount it.

import { createServer, request as httpRequest } from "node:http";
import { connect as netConnect, BlockList, isIP } from "node:net";
import { lookup } from "node:dns/promises";
import { readFileSync, statSync } from "node:fs";
import { pathToFileURL } from "node:url";

/** The ports the proxy opens: HTTPS through a tunnel, HTTP forwarded. */
export const TUNNEL_PORT = 443;
export const HTTP_PORT = 80;

// Every address the proxy refuses to connect to: nothing on it is the public internet. Two lists,
// one per family: Node's BlockList also checks an IPv4 address against IPv6 rules (as IPv4-mapped),
// so one list holding ::ffff:0:0/96 would match every IPv4 address. IPv4-mapped IPv6 addresses are
// turned into IPv4 here and judged by the IPv4 list.
const BLOCKED_V4 = new BlockList();
for (const [network, prefix] of [
  ["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8], ["169.254.0.0", 16],
  ["172.16.0.0", 12], ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.31.196.0", 24], ["192.52.193.0", 24], ["192.88.99.0", 24], ["192.168.0.0", 16], ["192.175.48.0", 24],
  ["198.18.0.0", 15], ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 4], ["240.0.0.0", 4],
]) BLOCKED_V4.addSubnet(network, prefix, "ipv4");
// NAT64 (64:ff9b::/96) embeds any IPv4 address, private ones too, so it is refused as a whole.
const BLOCKED_V6 = new BlockList();
for (const [network, prefix] of [
  ["::", 96], ["::ffff:0:0:0", 96], ["64:ff9b::", 96], ["64:ff9b:1::", 48], ["100::", 64],
  ["2001::", 23], ["2001:db8::", 32], ["2002::", 16], ["fc00::", 7], ["fe80::", 10], ["fec0::", 10], ["ff00::", 8],
]) BLOCKED_V6.addSubnet(network, prefix, "ipv6");

/** An IPv4-mapped IPv6 address (::ffff:a.b.c.d or ::ffff:hhhh:hhhh, any spelling) as IPv4, else undefined. */
function mappedIPv4(address) {
  let canonical;
  try { canonical = new URL(`http://[${address}]/`).hostname.slice(1, -1).toLowerCase(); } catch { return undefined; }
  const hex = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(canonical);
  if (!hex) return undefined;
  const high = parseInt(hex[1], 16);
  const low = parseInt(hex[2], 16);
  return `${high >> 8}.${high & 255}.${low >> 8}.${low & 255}`;
}

/** Whether an address is one the proxy never connects to. */
export function addressBlocked(address) {
  // A scoped address (fe80::1%eth0, ::ffff:127.0.0.1%1) is local by nature; a DNS answer never has one.
  if (typeof address !== "string" || address.includes("%")) return true;
  const family = isIP(address);
  if (family === 4) return BLOCKED_V4.check(address, "ipv4");
  if (family === 6) {
    const v4 = mappedIPv4(address);
    if (v4 !== undefined) return BLOCKED_V4.check(v4, "ipv4");
    return BLOCKED_V6.check(address, "ipv6");
  }
  return true;
}

/**
 * A host name as the proxy compares it: lower case, no trailing dot. Undefined when it isn't a DNS
 * name of at least two labels (an IP literal, `localhost`, a single label, anything with other
 * characters), which the proxy refuses whatever the list says.
 */
export function normalHost(raw) {
  if (typeof raw !== "string") return undefined;
  let host = raw.trim().toLowerCase();
  if (host.endsWith(".")) host = host.slice(0, -1);
  if (host.length === 0 || host.length > 253 || isIP(host) !== 0) return undefined;
  const labels = host.split(".");
  if (labels.length < 2) return undefined;
  for (const label of labels) {
    if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) return undefined;
  }
  // The last label is never all digits (no numeric "names" that some resolvers read as addresses).
  if (/^\d+$/.test(labels[labels.length - 1])) return undefined;
  return host;
}

/**
 * Names an agent can't propose (#220): they name this machine or a local or internal network. The
 * same list as core's security/egress-allow.ts `egressProposalRefusal`; scripts/smoke-egress-proxy.sh
 * checks both decide the same. A refusal for one of these doesn't suggest proposing it.
 */
export const LOCAL_SUFFIXES = ["localhost", "local", "internal", "home.arpa", "lan", "intranet", "corp", "localdomain", "test", "invalid", "example", "onion", "home", "arpa", "svc", "private"];

/** Whether an agent may propose this normalised name. */
export function proposable(host) {
  return !LOCAL_SUFFIXES.some((suffix) => host === suffix || host.endsWith(`.${suffix}`));
}

/**
 * The allow-list's entries, normalised: `example.com` (that name only) or `*.example.com` (any name
 * under it, not the name itself). Anything else is dropped and reported.
 */
export function parseAllowList(entries) {
  const exact = new Set();
  const suffixes = new Set();
  const dropped = [];
  for (const entry of Array.isArray(entries) ? entries : []) {
    if (typeof entry !== "string") { dropped.push(String(entry)); continue; }
    const wildcard = entry.trim().startsWith("*.");
    const host = normalHost(wildcard ? entry.trim().slice(2) : entry);
    if (!host) { dropped.push(entry); continue; }
    (wildcard ? suffixes : exact).add(host);
  }
  return { exact, suffixes, dropped };
}

/** Whether a normalised host is on a parsed allow-list. */
export function hostAllowed(host, list) {
  if (list.exact.has(host)) return true;
  for (const suffix of list.suffixes) {
    if (host.endsWith("." + suffix)) return true;
  }
  return false;
}

/**
 * The decision before any connection: the host and port, from what the sandbox asked for. Returns
 * `{ host, port }` or `{ refused }` with the reason the sandbox is told.
 */
export function judgeTarget(rawHost, port, kind, list) {
  const wantPort = kind === "connect" ? TUNNEL_PORT : HTTP_PORT;
  if (port !== wantPort) return { refused: `port ${port} is not allowed (${kind === "connect" ? "HTTPS tunnels go to port 443" : "plain HTTP goes to port 80"})` };
  const host = normalHost(rawHost);
  // What the sandbox sent is repeated only when it is an address or a name: never other text (a path or query).
  if (!host) return { refused: `${shownTarget(rawHost)} is not a domain name (addresses and single names are never allowed)` };
  if (!hostAllowed(host, list)) {
    return { refused: proposable(host)
      ? `${host} is not on the sandbox's egress allow-list. The owner can approve it: ask with a mindstone-network-proposal block naming ${host}`
      : `${host} is not on the sandbox's egress allow-list, and names a local or internal network, which the sandbox is never allowed to reach` };
  }
  return { host, port };
}

/**
 * The gateway's own web fetches (#342, `web_fetch`): the same rules as the sandbox's, run in the
 * gateway process with this module imported there, never through this proxy. The difference is the
 * list: any public name (`fetchAllow` null), or only the names on the admin's `tools.web.fetchAllow`
 * (a parsed allow-list). Local and internal names (LOCAL_SUFFIXES) are refused either way, and the
 * port must be the scheme's own (80 for http, 443 for https). Returns `{ host, port }` or `{ refused }`.
 * The sandbox's path (`judgeTarget`) never calls this, and this never reads the sandbox's list.
 */
export function judgeGatewayTarget(rawHost, port, scheme, fetchAllow) {
  const wantPort = scheme === "https" ? TUNNEL_PORT : scheme === "http" ? HTTP_PORT : undefined;
  if (wantPort === undefined) return { refused: `${String(scheme).slice(0, 20)} is not allowed (http and https only)` };
  // The name first: for http://mongodb:27017/ the reason worth giving is the name, not the port.
  const host = normalHost(rawHost);
  if (!host) return { refused: `${shownTarget(rawHost)} is not a public domain name (addresses, single names and local names are never fetched)` };
  if (!proposable(host)) return { refused: `${host} names a local or internal network, which is never fetched` };
  if (port !== wantPort) return { refused: `port ${port} is not allowed (${scheme} goes to port ${wantPort})` };
  if (fetchAllow && !hostAllowed(host, fetchAllow)) return { refused: `${host} is not on the admin's list of sites the agent may fetch (tools.web.fetchAllow)` };
  return { host, port };
}

/** A name's addresses as the proxy resolves them: the name made absolute, every address, as answered. */
export function resolveAddresses(name) {
  return lookup(`${name}.`, { all: true, verbatim: true }).then((rows) => rows.map((row) => row.address));
}

/** A refused target as the refusal and the log show it: itself if it is an address or name-like, else "the target". */
export function shownTarget(raw) {
  const text = String(raw ?? "");
  return /^[A-Za-z0-9.:\[\]-]{1,253}$/.test(text) ? text : "the target";
}

/** Resolved addresses → the one to connect to, or the reason none may be used. */
export function judgeAddresses(host, addresses) {
  if (addresses.length === 0) return { refused: `${host} does not resolve` };
  const blocked = addresses.find((entry) => addressBlocked(entry));
  if (blocked) return { refused: `${host} resolves to a private or reserved address (${blocked})` };
  return { address: addresses[0] };
}

// --------------------------------------------------------------------------------------------
// The server

function log(fields) {
  process.stdout.write(JSON.stringify({ time: new Date().toISOString(), ...fields }) + "\n");
}

function makeAllowListReader(file) {
  // Keyed on inode too: the gateway replaces the file by rename, which always gives a new inode,
  // so a same-size list written within the same mtime tick is still read.
  let cached = { mtimeMs: -1, size: -1, ino: -1, list: parseAllowList([]) };
  return () => {
    let stats;
    try { stats = statSync(file); } catch {
      if (cached.mtimeMs !== 0) { cached = { mtimeMs: 0, size: 0, ino: 0, list: parseAllowList([]) }; log({ event: "allow_list", entries: 0, note: "no allow-list file: everything is refused" }); }
      return cached.list;
    }
    if (stats.mtimeMs === cached.mtimeMs && stats.size === cached.size && stats.ino === cached.ino) return cached.list;
    let list = parseAllowList([]);
    try {
      const parsed = JSON.parse(readFileSync(file, "utf8"));
      list = parseAllowList(parsed?.allow);
      log({ event: "allow_list", entries: list.exact.size + list.suffixes.size, dropped: list.dropped.slice(0, 20) });
    } catch (error) {
      log({ event: "allow_list", entries: 0, note: `the allow-list file could not be read (${error.message}): everything is refused` });
    }
    cached = { mtimeMs: stats.mtimeMs, size: stats.size, ino: stats.ino, list };
    return list;
  };
}

/** An address as it goes in a URL or a CONNECT line: IPv6 in brackets. */
function addressInUrl(address) {
  return isIP(address) === 6 ? `[${address}]` : address;
}

/** `http://host:port` → { host, port } of an upstream proxy (an enterprise's), set by the admin in the environment only. */
export function parseUpstream(raw) {
  if (!raw) return undefined;
  const url = new URL(raw);
  if (url.protocol !== "http:" || url.username || url.password || (url.pathname && url.pathname !== "/")) throw new Error("MINDSTONE_EGRESS_UPSTREAM must be http://host:port, with no path or credentials");
  return { host: url.hostname.replace(/^\[|\]$/g, ""), port: Number(url.port || 80) };
}

export function startProxy({ port = 3128, host = "0.0.0.0", allowFile, upstream, resolve = resolveAddresses, connectTimeoutMs = 15_000, idleMs = 120_000, maxConnections = 256, upstreamNames = false, revokeCheckMs = 2_000 } = {}) {
  const readAllowList = makeAllowListReader(allowFile);
  // Open requests of both kinds (tunnels and plain HTTP), counted from the moment one is taken on,
  // before any await, so a burst can't all pass the check while their lookups are pending.
  let open = 0;
  const take = () => { if (open >= maxConnections) return false; open += 1; return true; };
  const release = () => { open -= 1; };

  // Connections now open to an allowed name, so a name taken off the list closes them too: every
  // revokeCheckMs the list is read again (only if the file changed), and a tunnel or request whose
  // name it no longer allows is closed, with a "revoked" line in the log.
  const live = new Set();
  const track = (kind, host, close) => {
    const entry = { kind, host, close };
    live.add(entry);
    return () => live.delete(entry);
  };
  const sweeper = setInterval(() => {
    if (live.size === 0) return;
    const list = readAllowList();
    for (const entry of [...live]) {
      if (hostAllowed(entry.host, list)) continue;
      live.delete(entry);
      log({ kind: entry.kind, host: entry.host, decision: "revoked", reason: `${entry.host} is no longer on the allow-list (taken off it, or the list can't be read); the open connection was closed` });
      entry.close();
    }
  }, revokeCheckMs);
  sweeper.unref();

  // Where to connect for an allowed host. The name is always resolved here and refused if any of
  // its addresses is private or reserved, with or without an upstream proxy: an enterprise proxy
  // usually reaches the internal network, so it is never trusted to refuse those itself. The
  // connection goes to the address checked here, so an answer that changes between lookups can't
  // move it: directly, or through the upstream proxy as `CONNECT <address>:443` (plain HTTP: the
  // address in the request line, the name in Host). Only with upstreamNames (the admin's
  // MINDSTONE_EGRESS_UPSTREAM_NAMES=1, for an upstream that filters by name) does the upstream get
  // the name; it then resolves it again itself, and refusing internal answers is its job too.
  async function route(target) {
    let addresses;
    try { addresses = await resolve(target.host); } catch { addresses = []; }
    const judged = judgeAddresses(target.host, addresses);
    if (judged.refused) return judged;
    if (upstream) return { address: upstream.host, port: upstream.port, viaUpstream: true, checked: judged.address, upstreamTarget: upstreamNames ? target.host : addressInUrl(judged.address) };
    return { address: judged.address, port: target.port, viaUpstream: false, checked: judged.address };
  }

  const server = createServer(async (req, res) => {
    const started = Date.now();
    // A request for the proxy itself (a relative path): only the health check.
    if (req.url?.startsWith("/")) {
      if (req.url === "/healthz" && req.method === "GET") {
        const list = readAllowList();
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ ok: true, entries: list.exact.size + list.suffixes.size }));
      } else res.writeHead(404).end();
      return;
    }
    let url;
    try { url = new URL(req.url ?? ""); } catch { url = undefined; }
    if (!url || url.protocol !== "http:" || url.username || url.password) {
      log({ kind: "http", decision: "refused", reason: "not an absolute http:// URL" });
      res.writeHead(400, { "content-type": "text/plain" }).end("The sandbox's proxy forwards http:// URLs and tunnels HTTPS (CONNECT) only.\n");
      return;
    }
    if (!take()) {
      log({ kind: "http", decision: "refused", reason: "too many open connections" });
      res.writeHead(503, { "content-type": "text/plain" }).end("Refused by the sandbox's egress proxy: too many open connections\n");
      return;
    }
    let released = false;
    const done = () => { if (!released) { released = true; release(); } };
    res.on("close", done);
    const target = judgeTarget(url.hostname, Number(url.port || 80), "http", readAllowList());
    const routed = target.refused ? target : await route(target);
    if (routed.refused) {
      log({ kind: "http", host: shownTarget(url.hostname), port: Number(url.port || 80), decision: "refused", reason: routed.refused });
      res.writeHead(403, { "content-type": "text/plain" }).end(`Refused by the sandbox's egress proxy: ${routed.refused}\n`);
      return;
    }
    // A sandbox that left during the lookup: its close has already fired, so nothing would untrack it.
    if (res.destroyed || req.destroyed) {
      log({ kind: "http", host: target.host, port: target.port, decision: "failed", reason: "the sandbox closed the connection before it was opened" });
      return;
    }
    const untrack = track("http", target.host, () => { outgoing.destroy(); res.destroy(); });
    res.on("close", untrack);
    const headers = { ...req.headers };
    for (const name of ["proxy-connection", "proxy-authorization", "connection", "keep-alive", "te", "trailer", "upgrade"]) delete headers[name];
    headers.host = target.host;
    const outgoing = httpRequest({
      host: routed.address, port: routed.port, method: req.method,
      path: routed.viaUpstream ? `http://${routed.upstreamTarget}${url.pathname}${url.search}` : `${url.pathname}${url.search}`,
      headers, setHost: false, timeout: connectTimeoutMs,
    });
    // A sandbox that goes away mid-request takes the outgoing request with it.
    res.on("close", () => outgoing.destroy());
    let down = 0;
    outgoing.on("response", (answer) => {
      res.writeHead(answer.statusCode ?? 502, answer.headers);
      answer.on("data", (chunk) => { down += chunk.length; });
      answer.pipe(res);
      answer.on("end", () => log({ kind: "http", host: target.host, port: target.port, address: routed.checked, upstream: routed.viaUpstream || undefined, decision: "allowed", status: answer.statusCode, down, ms: Date.now() - started }));
    });
    outgoing.on("timeout", () => outgoing.destroy(new Error("timed out")));
    outgoing.on("error", (error) => {
      log({ kind: "http", host: target.host, port: target.port, decision: "failed", reason: error.message });
      if (!res.headersSent) res.writeHead(502, { "content-type": "text/plain" }).end(`The sandbox's egress proxy could not reach ${target.host}: ${error.message}\n`);
      else res.destroy();
    });
    req.pipe(outgoing);
  });

  server.on("connect", async (req, client, head) => {
    const started = Date.now();
    const refuse = (status, reason, fields = {}) => {
      log({ kind: "connect", decision: "refused", reason, ...fields });
      client.end(`HTTP/1.1 ${status}\r\ncontent-type: text/plain\r\nconnection: close\r\n\r\nRefused by the sandbox's egress proxy: ${reason}\n`);
    };
    client.on("error", () => client.destroy());
    if (!take()) { refuse("503 Service Unavailable", "too many open connections"); return; }
    // The slot is given back once, when the client's socket closes, whatever stage it closed in:
    // during the lookup, while connecting, or mid-tunnel. Idle sockets are closed from here too.
    let released = false;
    let remote;
    client.on("close", () => {
      if (!released) { released = true; release(); }
      remote?.destroy();
    });
    client.setTimeout(idleMs, () => client.destroy());
    const match = /^([^:\s]+):(\d{1,5})$/.exec(req.url ?? "");
    if (!match) { refuse("400 Bad Request", "CONNECT needs host:port"); return; }
    const target = judgeTarget(match[1], Number(match[2]), "connect", readAllowList());
    if (target.refused) { refuse("403 Forbidden", target.refused, { host: shownTarget(match[1]), port: Number(match[2]) }); return; }
    const routed = await route(target);
    if (routed.refused) { refuse("403 Forbidden", routed.refused, { host: target.host, port: target.port }); return; }
    if (client.destroyed) { log({ kind: "connect", host: target.host, port: target.port, decision: "failed", reason: "the sandbox closed the connection before it was opened" }); return; }
    client.on("close", track("connect", target.host, () => { client.destroy(); remote?.destroy(); }));

    let up = head.length;
    let down = 0;
    let settled = false;
    const server = netConnect({ host: routed.address, port: routed.port });
    remote = server;
    server.setTimeout(idleMs, () => server.destroy());
    const finish = (decision, reason) => {
      if (settled) return;
      settled = true;
      log({ kind: "connect", host: target.host, port: target.port, address: routed.checked, upstream: routed.viaUpstream || undefined, decision, reason, up, down, ms: Date.now() - started });
    };
    const timer = setTimeout(() => server.destroy(new Error("timed out connecting")), connectTimeoutMs);
    server.on("error", (error) => {
      clearTimeout(timer);
      if (!client.destroyed && down === 0) client.end(`HTTP/1.1 502 Bad Gateway\r\ncontent-type: text/plain\r\nconnection: close\r\n\r\nThe sandbox's egress proxy could not reach ${target.host}: ${error.message}\n`);
      else client.destroy();
      finish("failed", error.message);
    });
    let relaying = false;
    server.on("close", () => { if (!relaying) finish("failed", "closed before the tunnel opened"); });
    const relay = () => {
      relaying = true;
      if (head.length) server.write(head);
      client.on("data", (chunk) => { up += chunk.length; });
      server.on("data", (chunk) => { down += chunk.length; });
      client.pipe(server);
      server.pipe(client);
      client.on("close", () => { server.destroy(); finish("allowed"); });
      server.on("close", () => { client.destroy(); finish("allowed"); });
    };
    server.on("connect", () => {
      clearTimeout(timer);
      if (!routed.viaUpstream) {
        client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
        relay();
        return;
      }
      // Through the enterprise proxy: ask it for the tunnel, and hand its answer to the sandbox.
      server.write(`CONNECT ${routed.upstreamTarget}:${target.port} HTTP/1.1\r\nhost: ${routed.upstreamTarget}:${target.port}\r\n\r\n`);
      let reply = Buffer.alloc(0);
      const onData = (chunk) => {
        reply = Buffer.concat([reply, chunk]);
        const end = reply.indexOf("\r\n\r\n");
        if (end === -1) { if (reply.length > 16_384) server.destroy(new Error("the upstream proxy's answer is too long")); return; }
        server.off("data", onData);
        const status = /^HTTP\/1\.[01] (\d{3})/.exec(reply.subarray(0, end).toString("latin1"));
        if (!status || status[1] !== "200") { server.destroy(new Error(`the upstream proxy answered ${status ? status[1] : "something else"}`)); return; }
        client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
        const rest = reply.subarray(end + 4);
        if (rest.length) { down += rest.length; client.write(rest); }
        relay();
      };
      server.on("data", onData);
    });
  });

  server.on("clientError", (_error, socket) => socket.destroy());
  server.on("close", () => clearInterval(sweeper));
  server.headersTimeout = 15_000;
  server.timeout = idleMs;
  server.requestTimeout = 60_000;
  return new Promise((resolveStarted) => server.listen(port, host, () => resolveStarted(server)));
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const upstream = parseUpstream(process.env.MINDSTONE_EGRESS_UPSTREAM ?? "");
  const allowFile = process.env.EGRESS_ALLOW_FILE ?? "/run/mindstone-egress/allow.json";
  const port = Number(process.env.EGRESS_PORT ?? 3128);
  const upstreamNames = process.env.MINDSTONE_EGRESS_UPSTREAM_NAMES === "1";
  await startProxy({ port, allowFile, upstream, upstreamNames });
  log({ event: "started", port, allowFile, upstream: upstream ? `${upstream.host}:${upstream.port}` : undefined, upstreamNames: upstream ? upstreamNames : undefined });
}
