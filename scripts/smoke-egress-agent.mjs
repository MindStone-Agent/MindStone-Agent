// The egress proxy per agent (#396, S3): rows EG1 to EG11 and S3′'s two (the id alone never opens a list; the right
// id with the wrong credential gets 407), against the real proxy (sandbox/egress/proxy.mjs) run in this process. Two
// loopback addresses stand for two sandbox networks: a connection to 127.0.0.1 arrives on 127.0.0.1, one to 127.0.0.2
// on 127.0.0.2 (Linux routes all of 127/8 to loopback). One proxy listens on `::`, where those arrive as
// ::ffff:127.0.0.x, and one on 0.0.0.0, where they arrive as plain IPv4, as in production (EG11). A stub resolver
// gives public addresses, and a stub upstream proxy stands in for the internet, so an allowed tunnel opens with 200.
// Then core's sandbox egress store (the effective lists, PQ20) and the gateway sync's version 2 file, from the build.
// Run by scripts/smoke-egress-agent.sh (npm run smoke:egress-agent). Ports: MINDSTONE_SMOKE_PORT_BASE + 95 to + 99.
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import { connect } from "node:net";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const { startProxy } = await import(process.env.PROXY_MODULE || join(ROOT, "sandbox/egress/proxy.mjs"));
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-egress-agent-"));
const BASE = Number(process.env.MINDSTONE_SMOKE_PORT_BASE || 45800);
const [P6, P4, PV1, UP] = [BASE + 96, BASE + 97, BASE + 98, BASE + 99];
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, detail));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const hex = (value) => createHash("sha256").update(value).digest("hex");

const A = "ua-k3x9q2m8p1z7";
const B = "ca-43649dd6642d69aa4a9d";
const C = "ua-m2n4b6v8c0x1";
const CRED_A = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const CRED_B = "Zx_9-Yw8Vu7Ts6Rq5Po4Nm3Lk2Ji1Hg0Fe9Dc8Ba7Zy";
const NET_A = "127.0.0.1";
const NET_B = "127.0.0.2";
const NET_UNKNOWN = "127.0.0.3";
const ALLOW = join(WORK, "allow.json");
const MAP = join(WORK, "networks.json");
const ALLOW_V1 = join(WORK, "allow-v1.json");
const replace = (file, value) => { const temporary = `${file}.${Date.now()}.tmp`; writeFileSync(temporary, JSON.stringify(value)); renameSync(temporary, file); };
const allowV2 = (over = {}) => ({
  version: 2,
  sandboxes: {
    [A]: { credentialSha256: hex(CRED_A), allow: ["pypi.org", "*.pypi.org"] },
    [B]: { credentialSha256: hex(CRED_B), allow: ["registry.npmjs.org"] },
    ...over,
  },
});
replace(ALLOW, allowV2());
replace(MAP, { [NET_A]: A, [NET_B]: B });
replace(ALLOW_V1, { allow: ["pypi.org"] });

// Stub resolver: public addresses, except names starting files. (a private address).
const resolve = async (name) => (name.startsWith("files.") ? ["10.0.0.5"] : ["93.184.216.34"]);
// Stub upstream proxy: answers any CONNECT with 200 and holds the tunnel open; answers plain HTTP with what it saw.
const upstreamSaw = [];
const upstream = createServer((req, res) => { upstreamSaw.push(req.headers); res.writeHead(200, { "content-type": "text/plain" }).end("upstream-ok"); });
// Like a real server, it closes its side when the other side does, so a tunnel the sandbox closes is closed end to end.
upstream.on("connect", (req, socket) => { socket.write("HTTP/1.1 200 Connection Established\r\n\r\n"); socket.on("error", () => {}); socket.on("end", () => socket.end()); socket.resume(); });
await new Promise((r) => upstream.listen(UP, "127.0.0.1", r));

// The proxy's JSON log lines, collected to check none holds a credential.
const logs = [];
const writeOut = process.stdout.write.bind(process.stdout);
process.stdout.write = (chunk, ...rest) => { const text = String(chunk); if (text.startsWith("{")) { logs.push(text); return true; } return writeOut(chunk, ...rest); };

const options = { allowFile: ALLOW, networkMapFile: MAP, upstream: { host: "127.0.0.1", port: UP }, resolve, revokeCheckMs: 150, maxPerSandbox: 3 };
const proxies = [
  await startProxy({ ...options, port: P6, host: "::" }),
  await startProxy({ ...options, port: P4, host: "0.0.0.0" }),
  await startProxy({ port: PV1, host: "0.0.0.0", allowFile: ALLOW_V1, networkMapFile: MAP, upstream: { host: "127.0.0.1", port: UP }, resolve, revokeCheckMs: 150 }),
];
const basic = (user, password) => `Basic ${Buffer.from(`${user}:${password}`).toString("base64")}`;

/** CONNECT through the proxy at network:port. Resolves { status, head, socket } (the socket left open on 200). */
function tunnel(network, port, host, authorization) {
  return new Promise((resolveTunnel) => {
    const socket = connect({ host: network, port });
    let data = "";
    const done = (value) => { clearTimeout(timer); resolveTunnel(value); };
    const timer = setTimeout(() => { socket.destroy(); done({ status: 0, head: data }); }, 5000);
    socket.on("error", (error) => done({ status: 0, head: String(error.message) }));
    socket.on("data", (chunk) => {
      data += chunk.toString("latin1");
      const end = data.indexOf("\r\n\r\n");
      if (end === -1) return;
      const status = Number(/^HTTP\/1\.[01] (\d{3})/.exec(data)?.[1] ?? 0);
      socket.removeAllListeners("data");
      if (status !== 200) { socket.on("close", () => done({ status, head: data })); socket.resume(); return; }
      done({ status, head: data, socket });
    });
    socket.on("connect", () => socket.write(`CONNECT ${host}:443 HTTP/1.1\r\nhost: ${host}:443\r\n${authorization ? `proxy-authorization: ${authorization}\r\n` : ""}\r\n`));
  });
}
/** Plain HTTP through the proxy. Resolves { status, body, headers }. */
function plain(network, port, url, authorization) {
  return new Promise((resolvePlain) => {
    const socket = connect({ host: network, port });
    let data = "";
    socket.on("error", (error) => resolvePlain({ status: 0, body: String(error.message) }));
    socket.on("data", (chunk) => { data += chunk.toString("latin1"); });
    socket.on("close", () => resolvePlain({ status: Number(/^HTTP\/1\.[01] (\d{3})/.exec(data)?.[1] ?? 0), body: data }));
    socket.on("connect", () => socket.write(`GET ${url} HTTP/1.1\r\nhost: ${new URL(url).host}\r\nconnection: close\r\n${authorization ? `proxy-authorization: ${authorization}\r\n` : ""}\r\n`));
  });
}
const closed = (socket) => new Promise((r) => { if (socket.destroyed) r(true); else { socket.on("close", () => r(true)); setTimeout(() => r(socket.destroyed), 2000); } });

try {
  for (const [label, port] of [["::", P6], ["0.0.0.0", P4]]) {
    // --- EG1, EG2: each network's own list, with its own credential. ---
    let r = await tunnel(NET_A, port, "pypi.org", basic(A, CRED_A));
    check("EG1", `(${label}) a connection on A's network, with A's credential, to a domain on A's list opens`, r.status === 200, r.head);
    r.socket?.destroy();
    r = await tunnel(NET_B, port, "registry.npmjs.org", basic(B, CRED_B));
    check("EG2", `(${label}) a connection on B's network, with B's credential, to a domain on B's list opens`, r.status === 200, r.head);
    r.socket?.destroy();
    // --- EG3: A's domain on B's network. ---
    r = await tunnel(NET_B, port, "pypi.org", basic(B, CRED_B));
    check("EG3", `(${label}) a domain on A's list is refused on B's network (403)`, r.status === 403, r.head);
    // --- EG4: an unknown arrival address, whatever it sends. ---
    r = await tunnel(NET_UNKNOWN, port, "pypi.org", basic(A, CRED_A));
    check("EG4", `(${label}) an arrival address no sandbox has is refused (403), even with A's credential for A's domain`, r.status === 403 && /didn't arrive on a sandbox's network/.test(r.head), r.head);
    // --- EG5: no credential. ---
    r = await tunnel(NET_A, port, "pypi.org");
    check("EG5", `(${label}) a missing credential is refused 407, with a Basic challenge`, r.status === 407 && /proxy-authenticate: Basic realm="mindstone-egress"/i.test(r.head), r.head);
    // --- EG6: A's credential on B's network. ---
    r = await tunnel(NET_B, port, "pypi.org", basic(A, CRED_A));
    check("EG6", `(${label}) A's credential on B's network is refused 407, and A's list isn't used`, r.status === 407, r.head);
    // --- EG7: a user that isn't the network's sandbox. ---
    r = await tunnel(NET_A, port, "pypi.org", basic(B, CRED_B));
    check("EG7", `(${label}) B's user and credential on A's network are refused 407`, r.status === 407, r.head);
    r = await tunnel(NET_A, port, "pypi.org", basic(B, CRED_A));
    check("EG7", `(${label}) a user that isn't the network's sandbox is refused 407, even with that network's credential`, r.status === 407, r.head);
    // --- S3′: the id alone never opens a list; the right id with the wrong credential gets 407. ---
    r = await tunnel(NET_A, port, "pypi.org", basic(A, ""));
    check("S3", `(${label}) the id alone (A's id, no password) never opens A's list: 407`, r.status === 407, r.head);
    r = await tunnel(NET_A, port, "pypi.org", `Basic ${Buffer.from(A).toString("base64")}`);
    check("S3", `(${label}) the id alone (A's id, no colon) never opens A's list: 407`, r.status === 407, r.head);
    r = await tunnel(NET_A, port, "pypi.org", basic(A, CRED_B));
    check("S3", `(${label}) the right id with the wrong credential gets 407`, r.status === 407, r.head);
    r = await tunnel(NET_A, port, "pypi.org", basic(A, `${CRED_A.slice(0, -1)}d`));
    check("S3", `(${label}) the right id with a credential one character off gets 407`, r.status === 407, r.head);
  }

  // --- EG8: single names, and names that resolve to private addresses. ---
  let r = await tunnel(NET_A, P4, "pypi", basic(A, CRED_A));
  check("EG8", "a single name is refused (403)", r.status === 403 && /not a domain name/.test(r.head), r.head);
  r = await tunnel(NET_A, P4, "files.pypi.org", basic(A, CRED_A));
  check("EG8", "a name on the list that resolves to a private address is refused (403)", r.status === 403 && /private or reserved/.test(r.head), r.head);

  // --- EG9: each sandbox's share of the open connections. ---
  const held = [];
  for (let i = 0; i < 3; i += 1) held.push(await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A)));
  r = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  check("EG9", "a sandbox past its share of open connections is refused (503)", held.every((h) => h.status === 200) && r.status === 503, `${held.map((h) => h.status)} then ${r.status}`);
  const other = await tunnel(NET_B, P4, "registry.npmjs.org", basic(B, CRED_B));
  check("EG9", "another sandbox still opens while the first is at its share", other.status === 200, other.head);
  other.socket?.destroy();
  for (const h of held) h.socket?.destroy();
  await sleep(100);
  r = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  check("EG9", "the share is given back when the connections close", r.status === 200, r.head);
  r.socket?.destroy();

  // --- EG10: the neutral refusal; shared mode keeps version 1 and today's text. ---
  r = await tunnel(NET_A, P4, "crates.io", basic(A, CRED_A));
  check("EG10", "a domain off the sandbox's list gets the neutral refusal, naming the proposal block", r.status === 403 && r.head.includes("crates.io is not on this sandbox's allow-list. Ask for it with a mindstone-network-proposal block naming crates.io") && !/owner can approve/i.test(r.head), r.head);
  r = await tunnel(NET_UNKNOWN, PV1, "pypi.org");
  check("EG10", "shared mode (a version 1 file): a domain on the list opens with no credential", r.status === 200, r.head);
  r.socket?.destroy();
  r = await tunnel(NET_UNKNOWN, PV1, "crates.io");
  check("EG10", "shared mode keeps today's refusal text", r.status === 403 && /The owner can approve it/.test(r.head), r.head);
  r = await tunnel(NET_A, PV1, "pypi.org");
  check("EG4", "a version 1 file never serves a network mapped to a sandbox: the install list doesn't reach it (403)", r.status === 403 && /isn't per-agent/.test(r.head), r.head);

  // --- A file that fails to read isn't remembered: made readable (same size, time and inode), it's read again. ---
  // A new map, unreadable from the start (a new inode, so the proxy reads it and fails); then only its mode changes.
  if (process.getuid?.() === 0) fail("EG4", "the unreadable-map row runs as a user a mode of 000 stops (not root)", "root");
  const unreadable = `${MAP}.unreadable`;
  writeFileSync(unreadable, JSON.stringify({ [NET_A]: A, [NET_B]: B }));
  chmodSync(unreadable, 0o000);
  renameSync(unreadable, MAP);
  r = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  const whileUnreadable = r.status;
  r.socket?.destroy();
  const sharedWhileUnreadable = await tunnel(NET_A, PV1, "pypi.org");
  check("EG4", "while the map can't be read, a version 1 file serves no network the map might list (403)", sharedWhileUnreadable.status === 403, sharedWhileUnreadable.head);
  chmodSync(MAP, 0o644);
  r = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  check("EG4", "a network map that can't be read refuses (403), and once readable again is read again", whileUnreadable === 403 && r.status === 200, `${whileUnreadable} then ${r.status}`);
  r.socket?.destroy();

  // --- A refused tunnel is closed by the proxy even when the client never closes its side. ---
  // The client keeps its side open and sends a byte every half second: only the proxy can close it.
  const held403 = await new Promise((resolveHeld) => {
    const socket = connect({ host: NET_UNKNOWN, port: P4, allowHalfOpen: true });
    const started = Date.now();
    let trickle;
    const end = (value) => { clearInterval(trickle); resolveHeld(value); };
    socket.on("connect", () => {
      socket.write("CONNECT pypi.org:443 HTTP/1.1\r\nhost: pypi.org:443\r\n\r\n");
      trickle = setInterval(() => { if (!socket.destroyed) socket.write("x"); }, 500);
    });
    socket.on("data", () => {});
    socket.on("end", () => {});
    socket.on("error", () => end(Date.now() - started));
    socket.on("close", () => end(Date.now() - started));
    setTimeout(() => { socket.destroy(); end(-1); }, 9000);
  });
  check("EG4", "a refused tunnel whose client keeps its side open and keeps sending is closed by the proxy within seconds", held403 > 0 && held403 < 8000, `${held403} ms`);

  // --- Each request on a kept-alive connection is identified again. ---
  const twice = await new Promise((resolveTwice) => {
    const socket = connect({ host: NET_A, port: P4 });
    let data = "";
    socket.on("data", (chunk) => { data += chunk.toString("latin1"); });
    socket.on("close", () => resolveTwice(data));
    socket.on("error", () => resolveTwice(data));
    socket.on("connect", () => socket.write(`GET http://pypi.org/a HTTP/1.1\r\nhost: pypi.org\r\nproxy-authorization: ${basic(A, CRED_A)}\r\n\r\nGET http://pypi.org/b HTTP/1.1\r\nhost: pypi.org\r\nconnection: close\r\n\r\n`));
    setTimeout(() => { socket.destroy(); }, 5000);
  });
  const statuses = [...twice.matchAll(/HTTP\/1\.1 (\d{3})/g)].map((m) => m[1]);
  check("EG5", "on one kept-alive connection, a second request without the credential is refused 407", statuses.join() === "200,407", statuses.join());

  // --- The health check gives no count of sandboxes. ---
  const health = await fetch(`http://127.0.0.1:${P4}/healthz`).then((x) => x.json());
  check("EG10", "per-agent mode's health answer names no count of sandboxes", health.ok === true && health.version === 2 && !("sandboxes" in health), JSON.stringify(health));

  // --- EG11: the same sandbox from ::ffff:127.0.0.1 and from 127.0.0.1 (covered above on both listeners). ---
  const a6 = await tunnel(NET_A, P6, "pypi.org", basic(A, CRED_A));
  const a4 = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  check("EG11", "A is found from the mapped form (::ffff:127.0.0.1) and the plain form (127.0.0.1) alike", a6.status === 200 && a4.status === 200, `${a6.status} ${a4.status}`);
  a6.socket?.destroy();
  a4.socket?.destroy();

  // --- Plain HTTP follows the same rule, and the credential never leaves the proxy. ---
  let p = await plain(NET_A, P4, "http://pypi.org/simple/", basic(A, CRED_A));
  check("EG1", "plain HTTP on A's network with A's credential is forwarded", p.status === 200 && p.body.includes("upstream-ok"), p.body.slice(0, 200));
  check("EG5", "the forwarded request carries no Proxy-Authorization", upstreamSaw.length > 0 && upstreamSaw.every((h) => !("proxy-authorization" in h)), JSON.stringify(upstreamSaw.at(-1)));
  p = await plain(NET_A, P4, "http://pypi.org/simple/");
  check("EG5", "plain HTTP with no credential is refused 407, with a Basic challenge", p.status === 407 && /proxy-authenticate: Basic/i.test(p.body), p.body.slice(0, 200));
  p = await plain(NET_B, P4, "http://pypi.org/simple/", basic(A, CRED_A));
  check("EG6", "plain HTTP with A's credential on B's network is refused 407", p.status === 407, p.body.slice(0, 200));

  // --- #311's revocation, per sandbox: its list, its network and its credential. ---
  const openA = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  const openB = await tunnel(NET_B, P4, "registry.npmjs.org", basic(B, CRED_B));
  replace(ALLOW, allowV2({ [A]: { credentialSha256: hex(CRED_A), allow: ["*.pypi.org"] } }));
  check("EG10", "a domain taken off A's list closes A's open tunnel to it", openA.status === 200 && await closed(openA.socket), "still open");
  check("EG10", "B's open tunnel stays open", openB.status === 200 && !openB.socket.destroyed, "closed");
  replace(ALLOW, allowV2());
  const reA = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  replace(MAP, { [NET_A]: C, [NET_B]: B });
  check("EG10", "A's network mapped to another sandbox closes A's open tunnel", reA.status === 200 && await closed(reA.socket), "still open");
  const noEntry = await tunnel(NET_A, P4, "pypi.org", basic(C, CRED_A));
  check("EG4", "a network mapped to a sandbox with no allow-list entry yet is refused (403), and gets no other list", noEntry.status === 403 && /no allow-list entry yet/.test(noEntry.head), noEntry.head);
  replace(MAP, { [NET_A]: A, [NET_B]: B });
  const credA = await tunnel(NET_A, P4, "pypi.org", basic(A, CRED_A));
  replace(ALLOW, allowV2({ [A]: { credentialSha256: hex(`${CRED_A}x`), allow: ["pypi.org"] } }));
  check("EG10", "A made again with another credential closes A's open tunnel", credA.status === 200 && await closed(credA.socket), "still open");
  check("EG10", "B's tunnel survived all three", !openB.socket.destroyed, "closed");
  openB.socket.destroy();
  replace(ALLOW, allowV2());
  const shared = await tunnel(NET_UNKNOWN, PV1, "pypi.org");
  replace(ALLOW_V1, allowV2());
  check("EG10", "a shared-mode tunnel is closed when the file turns per-agent", shared.status === 200 && await closed(shared.socket), "still open");
  replace(ALLOW_V1, { allow: ["pypi.org"] });

  // --- The proxy's log: every decision is there, and no credential ever is. ---
  const secrets = [CRED_A, CRED_B, basic(A, CRED_A).slice(6), basic(B, CRED_B).slice(6)];
  check("EG5", "the log names the sandbox on its decisions, and holds no credential", logs.some((l) => l.includes(`"sandbox":"${A}"`)) && !logs.some((l) => secrets.some((s) => l.includes(s))), `${logs.length} lines`);

  // --- Core's store: the effective lists (PQ20), the file's safety. ---
  if (process.env.CORE_MODULE) {
    const core = await import(process.env.CORE_MODULE);
    const data = join(WORK, "data");
    mkdirSync(join(data, "admin"), { recursive: true });
    check("ST", "the store reads no file as empty lists", JSON.stringify(core.readSandboxEgress(data)) === JSON.stringify({ version: 1, agents: {}, owners: {} }));
    const written = core.writeSandboxEgress(data, { version: 1, agents: { [A]: ["PyPI.org", "not a domain", "pypi.org"], [B]: ["crates.io"], "default": ["x.org"] }, owners: { "user:alice": ["registry.npmjs.org"] } });
    const back = core.readSandboxEgress(data);
    check("ST", "the store writes whole and reads back normalized: ids only, domain names only, no repeats", JSON.stringify(back) === JSON.stringify(written) && JSON.stringify(back.agents) === JSON.stringify({ [A]: ["pypi.org"], [B]: ["crates.io"] }), JSON.stringify(back));
    check("ST", "the store's file is mode 0600", (statSync(core.sandboxEgressPath(data)).mode & 0o777) === 0o600, (statSync(core.sandboxEgressPath(data)).mode & 0o777).toString(8));
    const config = { sandbox: { egress: { allow: ["github.com"] } } };
    const caList = core.effectiveSandboxEgress({ config, lists: back, sandboxId: B });
    check("ST", "a configured agent's list is the install list plus its own", JSON.stringify(caList) === JSON.stringify(["github.com", "crates.io"]), JSON.stringify(caList));
    const uaList = core.effectiveSandboxEgress({ config, lists: back, sandboxId: A, ownerKey: "user:alice" });
    check("ST", "a User agent's list is its owner's plus its own, and never the install list (PQ20)", JSON.stringify(uaList) === JSON.stringify(["registry.npmjs.org", "pypi.org"]) && !uaList.includes("github.com"), JSON.stringify(uaList));
    check("ST", "a User agent with no owner list gets only its own", JSON.stringify(core.effectiveSandboxEgress({ config, lists: back, sandboxId: A })) === JSON.stringify(["pypi.org"]));
    check("ST", "an id that isn't a sandbox id gets nothing", core.effectiveSandboxEgress({ config, lists: back, sandboxId: "default" }).length === 0);
    const linkData = join(WORK, "linked");
    mkdirSync(join(linkData, "admin"), { recursive: true });
    symlinkSync(core.sandboxEgressPath(data), core.sandboxEgressPath(linkData));
    let code = "";
    try { core.readSandboxEgress(linkData); } catch (error) { code = error.code; }
    check("ST", "the store refuses a file that is a link (unsafe), never following it", code === "unsafe", code);
    writeFileSync(core.sandboxEgressPath(data), "{not json");
    code = "";
    try { core.readSandboxEgress(data); } catch (error) { code = error.code; }
    check("ST", "the store refuses a file that isn't JSON (unreadable)", code === "unreadable", code);
    writeFileSync(core.sandboxEgressPath(data), JSON.stringify({ version: 2, agents: {} }));
    code = "";
    try { core.readSandboxEgress(data); } catch (error) { code = error.code; }
    check("ST", "the store refuses a version it doesn't read (unreadable)", code === "unreadable", code);
    const before = readFileSync(core.sandboxEgressPath(data), "utf8");
    code = "";
    try { core.writeSandboxEgress(data, { version: 1, agents: {}, owners: {} }); } catch (error) { code = error.code; }
    check("ST", "the store never replaces a file it can't read: the write is refused, the file unchanged", code === "unreadable" && readFileSync(core.sandboxEgressPath(data), "utf8") === before, code);
    const fresh = join(WORK, "fresh");
    // About 2.5 MB written, over the 1 MiB the reader takes.
    const huge = Array.from({ length: 50000 }, (_, i) => `mirror-${i}.packages.some-long-registry-name.org`);
    code = "";
    try { core.writeSandboxEgress(fresh, { version: 1, agents: { [A]: huge }, owners: {} }); } catch (error) { code = error.code; }
    check("ST", "the store refuses a write larger than its reader takes (too_large), and writes nothing", code === "too_large" && JSON.stringify(core.readSandboxEgress(fresh)) === JSON.stringify({ version: 1, agents: {}, owners: {} }), code);
  } else fail("ST", "the core build's store is present (CORE_MODULE)", "not set");

  // --- The gateway's sync, version 2, read by the proxy. ---
  if (process.env.SYNC_MODULE) {
    const { startEgressAllowSync, egressAllowFileBodyV2 } = await import(process.env.SYNC_MODULE);
    const body = JSON.parse(egressAllowFileBodyV2([
      { id: A, credentialSha256: hex(CRED_A), allow: ["pypi.org"] },
      { id: B, credentialSha256: hex(CRED_B), allow: ["registry.npmjs.org"] },
      { id: "default", credentialSha256: hex("x"), allow: ["x.org"] },
      { id: C, credentialSha256: "not-hex", allow: ["x.org"] },
    ]));
    check("SY", "the sync's version 2 body has each sandbox by id, in order, and leaves out entries of another form", body.version === 2 && JSON.stringify(Object.keys(body.sandboxes)) === JSON.stringify([B, A].sort()) && Object.keys(body.sandboxes).length === 2 && !("allow" in body), JSON.stringify(body));
    const syncFile = join(WORK, "synced-allow.json");
    const sync = startEgressAllowSync({ file: syncFile, load: () => ({ config: { sandbox: { egress: { allow: ["github.com"] } } } }), intervalMs: 60_000, log: () => {}, perAgent: () => [{ id: A, credentialSha256: hex(CRED_A), allow: ["pypi.org"] }] });
    sync.stop();
    const synced = await startProxy({ ...options, port: BASE + 95, host: "0.0.0.0", allowFile: syncFile });
    proxies.push(synced);
    r = await tunnel(NET_A, BASE + 95, "pypi.org", basic(A, CRED_A));
    const refused = await tunnel(NET_A, BASE + 95, "github.com", basic(A, CRED_A));
    check("SY", "the proxy reads the sync's version 2 file: A's list opens, and the install list doesn't reach A", r.status === 200 && refused.status === 403, `${r.status} ${refused.status}`);
    r.socket?.destroy();
    const v1File = join(WORK, "synced-v1.json");
    const v1 = startEgressAllowSync({ file: v1File, load: () => ({ config: { sandbox: { egress: { allow: ["github.com"] } } } }), intervalMs: 60_000, log: () => {} });
    v1.stop();
    check("SY", "without per-agent mode the sync still writes version 1", readFileSync(v1File, "utf8") === `${JSON.stringify({ allow: ["github.com"] })}\n`, readFileSync(v1File, "utf8"));
  } else fail("SY", "the gateway build's sync is present (SYNC_MODULE)", "not set");
} catch (error) {
  fail("EG", "the smoke stopped on an error", error.stack);
} finally {
  process.stdout.write = writeOut;
  for (const p of proxies) p.close();
  upstream.close();
  rmSync(WORK, { recursive: true, force: true });
}

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the egress proxy picks a sandbox's list by the network it arrives on and its credential, and never another's (#396)");
process.exit(0);
