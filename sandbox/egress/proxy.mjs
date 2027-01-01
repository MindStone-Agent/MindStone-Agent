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
//
// Per-agent mode (#396, plan v1.2 2.7.2, rule R17): the allow-list file is version 2, one entry per sandbox (its
// credential's hash and its own list), and the sandbox manager writes a network map (`networks.json`: the proxy's
// address on each sandbox's network -> that sandbox's id) on a volume the proxy mounts read-only. Each connection is
// identified by the network it arrives on (its local address, an IPv4-mapped form made plain IPv4), then must carry
// `Proxy-Authorization: Basic` with that sandbox's id as the user and its credential, then is judged against that
// sandbox's list. An unknown arrival address is refused (403); a missing or wrong credential, or a user that isn't the
// network's sandbox, is refused 407. The id alone never opens a list, and no connection is ever answered from
// another sandbox's list or the install list. Each sandbox gets at most 64 of the 256 open connections.

import { createServer, request as httpRequest } from "node:http";
import { connect as netConnect, BlockList, isIP } from "node:net";
import { lookup } from "node:dns/promises";
import { readFileSync, statSync } from "node:fs";
import { createHash, timingSafeEqual } from "node:crypto";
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
export function judgeTarget(rawHost, port, kind, list, perAgent = false) {
  const wantPort = kind === "connect" ? TUNNEL_PORT : HTTP_PORT;
  if (port !== wantPort) return { refused: `port ${port} is not allowed (${kind === "connect" ? "HTTPS tunnels go to port 443" : "plain HTTP goes to port 80"})` };
  const host = normalHost(rawHost);
  // What the sandbox sent is repeated only when it is an address or a name: never other text (a path or query).
  if (!host) return { refused: `${shownTarget(rawHost)} is not a domain name (addresses and single names are never allowed)` };
  if (!hostAllowed(host, list)) {
    // Per-agent mode: a neutral refusal, since who approves depends on the agent (the owner for a configured agent,
    // an Admin for a User's).
    if (perAgent) {
      return { refused: proposable(host)
        ? `${host} is not on this sandbox's allow-list. Ask for it with a mindstone-network-proposal block naming ${host}`
        : `${host} is not on this sandbox's allow-list, and names a local or internal network, which a sandbox is never allowed to reach` };
    }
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

const SANDBOX_ID = /^(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})$/;
const SHA256_HEX = /^[0-9a-f]{64}$/;

/**
 * The allow-list file, parsed: version 1 `{ allow }` (shared mode: one list) or version 2 `{ version: 2, sandboxes }`
 * (per-agent mode: each sandbox's credential hash and list). An entry of another form is left out, and a file of
 * neither version is an empty version 1 list (everything refused).
 */
export function parseAllowFile(parsed) {
  if (parsed?.version === 2) {
    const sandboxes = new Map();
    const raw = parsed.sandboxes;
    if (raw && typeof raw === "object" && !Array.isArray(raw)) {
      for (const [id, entry] of Object.entries(raw)) {
        if (!SANDBOX_ID.test(id) || !SHA256_HEX.test(String(entry?.credentialSha256 ?? ""))) continue;
        sandboxes.set(id, { credentialSha256: entry.credentialSha256, list: parseAllowList(entry.allow) });
      }
    }
    return { version: 2, sandboxes };
  }
  return { version: 1, list: parseAllowList(parsed?.allow) };
}

/** The network map, parsed: a plain IPv4 address -> a sandbox id. Anything else is left out. */
export function parseNetworkMap(parsed) {
  const map = new Map();
  if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
    for (const [address, id] of Object.entries(parsed)) {
      if (isIP(address) === 4 && typeof id === "string" && SANDBOX_ID.test(id)) map.set(address, id);
    }
  }
  return map;
}

// A file read again only when it changed. Keyed on inode too: its writer replaces it by rename, which always gives a
// new inode, so a same-size file written within the same mtime tick is still read.
function makeFileReader(file, parse, empty, describe) {
  let cached = { mtimeMs: -1, size: -1, ino: -1, value: empty() };
  let lastFailure = "";
  return () => {
    let stats;
    try { stats = statSync(file); } catch {
      if (cached.mtimeMs !== 0) { cached = { mtimeMs: 0, size: 0, ino: 0, value: empty() }; log(describe.missing()); }
      return cached.value;
    }
    if (stats.mtimeMs === cached.mtimeMs && stats.size === cached.size && stats.ino === cached.ino) return cached.value;
    let value;
    try {
      value = parse(JSON.parse(readFileSync(file, "utf8")));
    } catch (error) {
      // Refused meanwhile, and read again on the next call: a read that failed once (no descriptor left, a file
      // half there) isn't remembered as the file's content.
      if (error.message !== lastFailure) log(describe.unreadable(error));
      lastFailure = error.message;
      const value = empty();
      value.failed = true;
      cached = { mtimeMs: -1, size: -1, ino: -1, value };
      return cached.value;
    }
    lastFailure = "";
    log(describe.read(value));
    cached = { mtimeMs: stats.mtimeMs, size: stats.size, ino: stats.ino, value };
    return value;
  };
}

function makeAllowListReader(file) {
  return makeFileReader(file, parseAllowFile, () => ({ version: 1, list: parseAllowList([]) }), {
    missing: () => ({ event: "allow_list", entries: 0, note: "no allow-list file: everything is refused" }),
    read: (value) => (value.version === 2
      ? { event: "allow_list", version: 2, sandboxes: value.sandboxes.size }
      : { event: "allow_list", entries: value.list.exact.size + value.list.suffixes.size, dropped: value.list.dropped.slice(0, 20) }),
    unreadable: (error) => ({ event: "allow_list", entries: 0, note: `the allow-list file could not be read (${error.message}): everything is refused` }),
  });
}

function makeNetworkMapReader(file) {
  return makeFileReader(file, parseNetworkMap, () => new Map(), {
    missing: () => ({ event: "network_map", networks: 0, note: "no network map (shared mode, or none written yet): in per-agent mode every connection is refused" }),
    read: (value) => ({ event: "network_map", networks: value.size }),
    unreadable: (error) => ({ event: "network_map", networks: 0, note: `the network map could not be read (${error.message}): in per-agent mode every connection is refused` }),
  });
}

/** The address a connection arrived on, as the network map names it: plain IPv4 (a mapped form made plain), or undefined. */
export function arrivalAddress(localAddress) {
  if (typeof localAddress !== "string") return undefined;
  if (isIP(localAddress) === 4) return localAddress;
  if (isIP(localAddress) === 6) return mappedIPv4(localAddress);
  return undefined;
}

/** `Proxy-Authorization: Basic <user:password>` -> { user, password }, or undefined. */
export function basicCredentials(header) {
  const match = /^Basic\s+([A-Za-z0-9+/=]{1,1024})$/i.exec(String(header ?? "").trim());
  if (!match) return undefined;
  const text = Buffer.from(match[1], "base64").toString("utf8");
  const at = text.indexOf(":");
  if (at <= 0) return undefined;
  return { user: text.slice(0, at), password: text.slice(at + 1) };
}

const sha256 = (value) => createHash("sha256").update(value).digest();

/**
 * R17: which sandbox a connection is, and its list, in per-agent mode. The network it arrived on decides the sandbox;
 * the credential must be that sandbox's, with its id as the user. Returns { id, list, credentialSha256 } or
 * { status, refused }. Shared mode (a version 1 file) returns { list } for every connection.
 */
export function identify(allow, readNetworkMap, localAddress, authorization) {
  const arrival = arrivalAddress(localAddress);
  if (allow.version !== 2) {
    // A version 1 file (shared mode) never serves a sandbox's own network: the install list never reaches a sandbox
    // per agent, even if the gateway went back to writing version 1.
    // A map that can't be read counts as listing every address (fail closed).
    const networkMap = readNetworkMap();
    if (arrival !== undefined && (networkMap.failed || networkMap.has(arrival))) return { status: 403, refused: "this is a sandbox's own network, and the allow-list file isn't per-agent: nothing is answered from the install list" };
    return { list: allow.list, arrival };
  }
  const id = arrival === undefined ? undefined : readNetworkMap().get(arrival);
  if (id === undefined) return { status: 403, refused: "this connection didn't arrive on a sandbox's network the proxy knows" };
  const entry = allow.sandboxes.get(id);
  if (!entry) return { status: 403, refused: "this sandbox has no allow-list entry yet" };
  const credentials = basicCredentials(authorization);
  const matches = credentials !== undefined && credentials.user === id && credentials.password.length > 0
    && timingSafeEqual(sha256(credentials.password), Buffer.from(entry.credentialSha256, "hex"));
  if (!matches) return { status: 407, refused: "this sandbox's egress credential is missing or wrong", id };
  return { id, arrival, list: entry.list, credentialSha256: entry.credentialSha256 };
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

export function startProxy({ port = 3128, host = "0.0.0.0", allowFile, networkMapFile, upstream, resolve = resolveAddresses, connectTimeoutMs = 15_000, idleMs = 120_000, maxConnections = 256, maxPerSandbox = 64, upstreamNames = false, revokeCheckMs = 2_000 } = {}) {
  const readAllowList = makeAllowListReader(allowFile);
  const readNetworkMap = networkMapFile ? makeNetworkMapReader(networkMapFile) : () => new Map();
  // Open requests of both kinds (tunnels and plain HTTP), counted from the moment one is taken on,
  // before any await, so a burst can't all pass the check while their lookups are pending. In per-agent mode each
  // sandbox also has its own share, so one agent can't use up everyone's.
  let open = 0;
  const perSandbox = new Map();
  const take = (id) => {
    if (open >= maxConnections) return false;
    if (id !== undefined && (perSandbox.get(id) ?? 0) >= maxPerSandbox) return false;
    open += 1;
    if (id !== undefined) perSandbox.set(id, (perSandbox.get(id) ?? 0) + 1);
    return true;
  };
  const release = (id) => {
    open -= 1;
    if (id !== undefined) { const left = (perSandbox.get(id) ?? 1) - 1; if (left > 0) perSandbox.set(id, left); else perSandbox.delete(id); }
  };

  // Connections now open to an allowed name, so a name taken off the list closes them too: every
  // revokeCheckMs the list is read again (only if the file changed), and a tunnel or request whose
  // name it no longer allows is closed, with a "revoked" line in the log.
  // In per-agent mode the check is against the sandbox's own list, and its network must still be that sandbox's
  // with the same credential: a connection whose network was mapped to another sandbox, or whose sandbox was made
  // again with another credential, is closed too.
  const live = new Set();
  const track = (kind, host, close, who = {}) => {
    const entry = { kind, host, close, ...who };
    live.add(entry);
    return () => live.delete(entry);
  };
  const stillAllowed = (entry, allow, networkMap) => {
    if (entry.id === undefined) return allow.version === 1 && !networkMap.failed && !(entry.arrival !== undefined && networkMap.has(entry.arrival)) && hostAllowed(entry.host, allow.list);
    if (allow.version !== 2 || networkMap.get(entry.arrival) !== entry.id) return false;
    const sandbox = allow.sandboxes.get(entry.id);
    return sandbox !== undefined && sandbox.credentialSha256 === entry.credentialSha256 && hostAllowed(entry.host, sandbox.list);
  };
  const sweeper = setInterval(() => {
    if (live.size === 0) return;
    const allow = readAllowList();
    const networkMap = readNetworkMap();
    for (const entry of [...live]) {
      if (stillAllowed(entry, allow, networkMap)) continue;
      live.delete(entry);
      log({ kind: entry.kind, host: entry.host, sandbox: entry.id, decision: "revoked", reason: `${entry.host} is no longer on the allow-list (taken off it, the list can't be read, or the sandbox's network or credential changed); the open connection was closed` });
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
        const allow = readAllowList();
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(allow.version === 2 ? { ok: true, version: 2 } : { ok: true, entries: allow.list.exact.size + allow.list.suffixes.size }));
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
    const allow = readAllowList();
    const who = identify(allow, readNetworkMap, req.socket.localAddress, req.headers["proxy-authorization"]);
    if (who.refused) {
      log({ kind: "http", sandbox: who.id, decision: "refused", reason: who.refused });
      res.writeHead(who.status, { "content-type": "text/plain", ...(who.status === 407 ? { "proxy-authenticate": 'Basic realm="mindstone-egress"' } : {}) }).end(`Refused by the sandbox's egress proxy: ${who.refused}\n`);
      return;
    }
    if (!take(who.id)) {
      log({ kind: "http", sandbox: who.id, decision: "refused", reason: "too many open connections" });
      res.writeHead(503, { "content-type": "text/plain" }).end("Refused by the sandbox's egress proxy: too many open connections\n");
      return;
    }
    let released = false;
    const done = () => { if (!released) { released = true; release(who.id); } };
    res.on("close", done);
    const target = judgeTarget(url.hostname, Number(url.port || 80), "http", who.list, allow.version === 2);
    const routed = target.refused ? target : await route(target);
    if (routed.refused) {
      log({ kind: "http", sandbox: who.id, host: shownTarget(url.hostname), port: Number(url.port || 80), decision: "refused", reason: routed.refused });
      res.writeHead(403, { "content-type": "text/plain" }).end(`Refused by the sandbox's egress proxy: ${routed.refused}\n`);
      return;
    }
    // A sandbox that left during the lookup: its close has already fired, so nothing would untrack it.
    if (res.destroyed || req.destroyed) {
      log({ kind: "http", host: target.host, port: target.port, decision: "failed", reason: "the sandbox closed the connection before it was opened" });
      return;
    }
    const untrack = track("http", target.host, () => { outgoing.destroy(); res.destroy(); }, { id: who.id, arrival: who.arrival, credentialSha256: who.credentialSha256 });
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
      answer.on("end", () => log({ kind: "http", sandbox: who.id, host: target.host, port: target.port, address: routed.checked, upstream: routed.viaUpstream || undefined, decision: "allowed", status: answer.statusCode, down, ms: Date.now() - started }));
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
    const allow = readAllowList();
    const who = identify(allow, readNetworkMap, client.localAddress, req.headers["proxy-authorization"]);
    const refuse = (status, reason, fields = {}) => {
      log({ kind: "connect", sandbox: who.id, decision: "refused", reason, ...fields });
      // Closed from here within seconds, whatever the client does with its side or sends: a deadline, not an idle timer.
      const deadline = setTimeout(() => client.destroy(), 5_000);
      deadline.unref?.();
      client.once("close", () => clearTimeout(deadline));
      const challenge = status.startsWith("407") ? 'proxy-authenticate: Basic realm="mindstone-egress"\r\n' : "";
      client.end(`HTTP/1.1 ${status}\r\ncontent-type: text/plain\r\n${challenge}connection: close\r\n\r\nRefused by the sandbox's egress proxy: ${reason}\n`);
    };
    client.on("error", () => client.destroy());
    if (who.refused) { refuse(who.status === 407 ? "407 Proxy Authentication Required" : "403 Forbidden", who.refused); return; }
    if (!take(who.id)) { refuse("503 Service Unavailable", "too many open connections"); return; }
    // The slot is given back once, when the client's socket closes, whatever stage it closed in:
    // during the lookup, while connecting, or mid-tunnel. Idle sockets are closed from here too.
    let released = false;
    let remote;
    client.on("close", () => {
      if (!released) { released = true; release(who.id); }
      remote?.destroy();
    });
    client.setTimeout(idleMs, () => client.destroy());
    const match = /^([^:\s]+):(\d{1,5})$/.exec(req.url ?? "");
    if (!match) { refuse("400 Bad Request", "CONNECT needs host:port"); return; }
    const target = judgeTarget(match[1], Number(match[2]), "connect", who.list, allow.version === 2);
    if (target.refused) { refuse("403 Forbidden", target.refused, { host: shownTarget(match[1]), port: Number(match[2]) }); return; }
    const routed = await route(target);
    if (routed.refused) { refuse("403 Forbidden", routed.refused, { host: target.host, port: target.port }); return; }
    if (client.destroyed) { log({ kind: "connect", host: target.host, port: target.port, decision: "failed", reason: "the sandbox closed the connection before it was opened" }); return; }
    client.on("close", track("connect", target.host, () => { client.destroy(); remote?.destroy(); }, { id: who.id, arrival: who.arrival, credentialSha256: who.credentialSha256 }));

    let up = head.length;
    let down = 0;
    let settled = false;
    const server = netConnect({ host: routed.address, port: routed.port });
    remote = server;
    server.setTimeout(idleMs, () => server.destroy());
    const finish = (decision, reason) => {
      if (settled) return;
      settled = true;
      log({ kind: "connect", sandbox: who.id, host: target.host, port: target.port, address: routed.checked, upstream: routed.viaUpstream || undefined, decision, reason, up, down, ms: Date.now() - started });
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
  // Per-agent mode: the sandbox manager's network map, read-only here. Used only while the allow-list file is version 2.
  const networkMapFile = process.env.MINDSTONE_EGRESS_NETWORK_MAP ?? "/run/mindstone-egress-map/networks.json";
  await startProxy({ port, allowFile, networkMapFile, upstream, upstreamNames });
  log({ event: "started", port, allowFile, upstream: upstream ? `${upstream.host}:${upstream.port}` : undefined, upstreamNames: upstream ? upstreamNames : undefined });
}
