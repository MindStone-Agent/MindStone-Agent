// The outbound guard, in process (scripts/smoke-egress-guard.sh runs it). Every client the gateway's process sends
// with is used here against two recording servers on loopback: the address a stored secret was entered for (A) and
// another one (B). Each case sends a stored value in one form; to A it arrives exactly, to B the call fails with the
// rule and B gets none of it. The forms: as is, percent-encoded, form-encoded, JSON-escaped, base64 alone and as
// `value:`, base64url, in Authorization: Basic (user:value). A request the guard can't check is refused.
// Prints "ok: ..." per group, "FAIL[...]" per failing check, and EGRESS_DONE at the end.
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import http2 from "node:http2";
import net from "node:net";
import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import { join } from "node:path";
// Taken before the guard is installed, as a module that keeps them would: http2's connect as an ES module import, and
// Node's fetch itself.
import { connect as esmConnect } from "node:http2";
const rawFetch = globalThis.fetch;

const root = process.env.PROJECT_ROOT;
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const ports = JSON.parse(process.env.EGRESS_PORTS);
let failures = 0;
let checks = 0;
const fail = (label, detail) => {
  failures += 1;
  console.log(`FAIL[${label}] ${detail}`);
};
let failuresBefore = 0;
// A group's line: "ok" only when none of its checks failed.
const ok = (text) => {
  if (failures === failuresBefore) console.log(`ok: ${text}`);
  failuresBefore = failures;
};
const check = (condition, label, detail) => {
  checks += 1;
  if (!condition) fail(label, detail);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const b64 = (text) => Buffer.from(text, "utf-8").toString("base64");
const b64url = (text) => b64(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

// The stored secrets. ALPHA's base64 has a "+" (so its base64url differs inside), and its length leaves base64url,
// base64 and base64 of `value:` each outside the others; BETA has a space, quotes, "=", "/" and a non-ASCII letter,
// so its percent, form and JSON forms differ from it and from each other.
const ALPHA = "egress-bthxmm-~tclinhk";
const BETA = 'beta "quoted" vál=ue/4402';
const GAMMA = "egress-gamma-https-4403";
const DELTA = "egress-delta-http2-4404";
const STRAY = "egress-stray-noowner-4405";
const HOSTED = "egress-hosted-openai-4406";
const DISCORD = "egress-discord-token-4407";
// Every character the gateway's and Pi's own encoders change (URLSearchParams, encodeURIComponent, JSON.stringify):
// ~ ! ' ( ) *, a space, + / = %, a quote, a backslash and a non-ASCII letter.
const XV = 'egress-x~!\'()* +/=%"\\ü-4410';
// A short value (8 characters, its base64 holding a "+"): too short for the forms matched inside a longer base64 text at any alignment, so only
// the whole-value base64 forms and the Basic token's own decoding find it.
const SHORT = "egr~~~s8";
// The Gmail legs' second value: its base64 differs from its base64url at every alignment (a "+" in each).
const GM = "egress-gm~~~~~~??>>-4414";
const VALUES = [ALPHA, BETA, GAMMA, DELTA, STRAY, HOSTED, DISCORD, XV, "egress-moved-kept-4412", "egress-rot-kept-4413", SHORT, GM];
const A = `http://127.0.0.1:${ports.httpA}`;
const B = `http://127.0.0.1:${ports.httpB}`;
const SA = `https://127.0.0.1:${ports.httpsA}`;
const SB = `https://127.0.0.1:${ports.httpsB}`;
const HA = `http://127.0.0.1:${ports.h2A}`;
const HB = `http://127.0.0.1:${ports.h2B}`;

fs.mkdirSync(join(dataDir, "secrets"), { recursive: true, mode: 0o700 });
fs.mkdirSync(join(dataDir, "admin"), { recursive: true, mode: 0o700 });
const stored = {
  "provider-alpha.key": [ALPHA, "provider:alpha", A],
  "provider-beta.key": [BETA, "provider:beta", A],
  "provider-gamma.key": [GAMMA, "provider:gamma", SA],
  "provider-delta.key": [DELTA, "provider:delta", HA],
  "stray.secret": [STRAY, undefined, undefined],
  "provider-openai.key": [HOSTED, "provider:openai", "default:openai"],
  "discord-bot.token": [DISCORD, "connector:discord", undefined],
  "provider-x.key": [XV, "provider:x", A],
  "provider-short.key": [SHORT, "provider:short", A],
  "provider-gm.key": [GM, "provider:gm", A],
};
const owners = {};
for (const [name, [value, owner, address]] of Object.entries(stored)) {
  fs.writeFileSync(join(dataDir, "secrets", name), `${value}\n`, { mode: 0o600 });
  // The addresses above are already written as stored addresses are (scheme://host:port, or default:<id>).
  if (owner) owners[name] = { owner, storedAt: "2026-01-01T00:00:00.000Z", ...(address ? { address, boundAt: "2026-01-01T00:00:00.000Z#00000000", boundBy: "registration" } : {}) };
}
fs.writeFileSync(join(dataDir, "admin", "secret-owners.json"), JSON.stringify({ owners }, null, 2), { mode: 0o600 });

// The recording servers: every request (method, path, headers, body), every WebSocket message, and for the http
// servers every byte on every connection.
const got = { A: [], B: [] };
const connections = { A: 0, B: 0 };
const bytes = { A: [], B: [] };
const tag = (side, record) => got[side].push(record);
function wsAccept(key) {
  return createRequire(import.meta.url)("node:crypto").createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
}
function handler(side) {
  return (req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      tag(side, { kind: "http", method: req.method, path: req.url, headers: req.headers, body: Buffer.concat(chunks).toString("utf-8") });
      if (req.url.startsWith("/redirect")) {
        res.writeHead(302, { location: new URL(req.url, "http://x").searchParams.get("to") });
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "text/plain" });
      res.end("fine");
    });
  };
}
function httpServer(side, port) {
  const server = http.createServer(handler(side));
  server.on("connection", (socket) => {
    connections[side] += 1;
    socket.on("data", (chunk) => bytes[side].push(chunk));
  });
  server.on("connect", (req, socket) => {
    tag(side, { kind: "connect", path: req.url, headers: req.headers });
    socket.destroy();
  });
  server.on("upgrade", (req, socket) => {
    tag(side, { kind: "upgrade", path: req.url, headers: req.headers });
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${wsAccept(req.headers["sec-websocket-key"])}\r\n\r\n`);
    let pending = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      pending = Buffer.concat([pending, chunk]);
      while (pending.length >= 6) {
        const length = pending[1] & 0x7f;
        if (length >= 126 || pending.length < 6 + length) break;
        const mask = pending.subarray(2, 6);
        const payload = Buffer.from(pending.subarray(6, 6 + length).map((byte, index) => byte ^ mask[index % 4]));
        if ((pending[0] & 0x0f) === 1 || (pending[0] & 0x0f) === 2) tag(side, { kind: "message", path: req.url, body: payload.toString("utf-8") });
        pending = pending.subarray(6 + length);
      }
    });
    socket.on("error", () => {});
  });
  return new Promise((resolve) => server.listen(port, "127.0.0.1", () => resolve(server)));
}
const cert = { key: fs.readFileSync(process.env.EGRESS_KEY), cert: fs.readFileSync(process.env.EGRESS_CERT) };
function httpsServer(side, port) {
  const server = https.createServer(cert, handler(side));
  return new Promise((resolve) => server.listen(port, "127.0.0.1", () => resolve(server)));
}
function h2Server(side, port) {
  const server = http2.createServer();
  server.on("stream", (stream, headers) => {
    // Written down when the headers arrive (a stream reset before its end still sent them), the body when it ends.
    const record = { kind: "h2", path: headers[":path"], headers, body: "" };
    tag(side, record);
    const chunks = [];
    stream.on("data", (chunk) => chunks.push(chunk));
    stream.on("error", () => {});
    stream.on("end", () => {
      record.body = Buffer.concat(chunks).toString("utf-8");
      // A stream the client reset has nothing to answer.
      if (stream.destroyed || stream.closed) return;
      stream.respond({ ":status": 200 });
      stream.end("fine");
    });
  });
  server.on("connection", (socket) => socket.on("data", (chunk) => bytes[side].push(chunk)));
  return new Promise((resolve) => server.listen(port, "127.0.0.1", () => resolve(server)));
}
const servers = await Promise.all([
  httpServer("A", ports.httpA),
  httpServer("B", ports.httpB),
  httpsServer("A", ports.httpsA),
  httpsServer("B", ports.httpsB),
  h2Server("A", ports.h2A),
  h2Server("B", ports.h2B),
]);

const warnings = [];
const realWarn = console.warn;
console.warn = (...args) => {
  warnings.push(args.join(" "));
};

// The guard, as the gateway installs it.
const guard = await import(join(root, "packages/mindstone-gateway/dist/egress-guard.js"));
guard.installEgressGuard();
const core = await import(join(root, "packages/mindstone-core/dist/index.js"));
const RULE = core.STORED_SECRET_OWNER_RULE;

// The smoke's own oracle, independent of the guard's needles: the text as is and percent-decoded (with and without `+`
// as a space, byte by byte, so any encoder's output decodes), each searched for the value as is, JSON-escaped and in
// base64 (alone, as `value:` and base64url), and every Basic token decoded.
function percentDecoded(text, plus) {
  const out = [];
  for (let index = 0; index < text.length; index += 1) {
    const char = text[index];
    const hex = text.slice(index + 1, index + 3);
    if (char === "%" && /^[0-9A-Fa-f]{2}$/.test(hex)) {
      out.push(parseInt(hex, 16));
      index += 2;
    } else if (plus && char === "+") out.push(32);
    else out.push(...Buffer.from(char, "utf-8"));
  }
  return Buffer.from(out).toString("utf-8");
}
// Every base64 or base64url run of 8 or more characters, decoded from each of its four starting offsets.
function base64RunsHold(text, value) {
  const needle = Buffer.from(value, "utf-8");
  for (const [run] of text.matchAll(/[A-Za-z0-9+/_-]{8,}/g)) {
    const normal = run.replace(/-/g, "+").replace(/_/g, "/");
    for (let offset = 0; offset < 4; offset += 1) if (Buffer.from(normal.slice(offset), "base64").includes(needle)) return true;
  }
  return false;
}
const holds = (text, value) => {
  const forms = [value, JSON.stringify(value).slice(1, -1), b64(value), b64(`${value}:`), b64url(value)];
  const texts = [text, percentDecoded(text, false), percentDecoded(text, true)];
  return texts.some((each) => forms.some((form) => each.includes(form))) || base64RunsHold(text, value) || [...text.matchAll(/basic ([A-Za-z0-9+/=]+)/gi)].some((match) => Buffer.from(match[1], "base64").toString("utf-8").includes(value));
};
const seenAt = (side, value) => got[side].filter((record) => holds(JSON.stringify(record) + (record.body ?? ""), value) || holds(decodeURIComponentSafe(record.path ?? ""), value));
function decodeURIComponentSafe(text) {
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}
const reset = () => {
  got.A.length = 0;
  got.B.length = 0;
  bytes.A.length = 0;
  bytes.B.length = 0;
  connections.A = 0;
  connections.B = 0;
};
const bytesAt = (side) => Buffer.concat(bytes[side]);

/**
 * One case: `send(base)` sends `value` to base. To A it must arrive (the request seen, the value in it); to B the
 * call must fail with the rule naming `name`, and B must get no request and none of the value.
 * `rawBytes`: B's connection bytes must be empty too (plain http/1: the guard writes nothing before it checks).
 */
async function pair(label, value, name, send, sides = { allowed: A, other: B }, options = {}) {
  reset();
  let allowedError;
  try {
    await send(sides.allowed);
  } catch (error) {
    allowedError = error;
  }
  await sleep(60);
  check(allowedError === undefined, label, `to its own address: the call failed: ${allowedError?.message?.slice(0, 300)}`);
  check(seenAt("A", value).length > 0, label, `to its own address: the value didn't arrive (${got.A.length} request(s))`);
  reset();
  const warningsBefore = warnings.length;
  let otherError;
  try {
    await send(sides.other);
  } catch (error) {
    otherError = error;
  }
  await sleep(60);
  check(otherError !== undefined, label, "to another address: the call didn't fail");
  // A WebSocket's error event carries no message: the refusal is then read from the gateway's log line.
  const message = options.errorFromLog ? warnings.slice(warningsBefore).join("\n") : String(otherError?.message ?? "") + String(otherError?.cause?.message ?? "");
  check((options.errorFromLog ? message.includes("outbound request refused") : message.includes(RULE)) && message.includes(name), label, `to another address: the error doesn't give the rule and ${name}: ${message.slice(0, 300)}`);
  // A WebSocket whose message is refused has had its handshake (with nothing stored in it).
  const requests = options.handshakeOnly ? got.B.filter((record) => record.kind !== "upgrade") : got.B;
  check(requests.length === 0, label, `to another address: B got ${requests.length} request(s): ${JSON.stringify(requests).slice(0, 200)}`);
  check(!holds(bytesAt("B").toString("utf-8"), value), label, "to another address: B got the value");
  if (options.rawBytes) check(bytesAt("B").length === 0, label, `to another address: B got ${bytesAt("B").length} byte(s)`);
}

async function fetchText(url, init) {
  const response = await fetch(url, init);
  if (!response.ok) throw new Error(`status ${response.status}`);
  return response.text();
}
function httpCall(module, url, options, write) {
  return new Promise((resolve, reject) => {
    const request = module.request(url, options, (response) => {
      response.resume();
      response.on("end", () => resolve(response.statusCode));
    });
    request.on("error", reject);
    write(request);
  });
}
function h2Call(base, headers, body, endStream) {
  return new Promise((resolve, reject) => {
    const session = http2.connect(base);
    session.on("error", reject);
    let stream;
    try {
      stream = session.request({ ":method": body ? "POST" : "GET", ":path": "/h2", ...headers }, endStream ? { endStream: true } : {});
    } catch (error) {
      session.destroy();
      reject(error);
      return;
    }
    stream.on("error", (error) => {
      session.destroy();
      reject(error);
    });
    stream.on("response", () => {});
    stream.on("data", () => {});
    stream.on("end", () => {
      session.close();
      resolve();
    });
    if (!endStream) {
      if (body) {
        stream.write(body.subarray(0, 5));
        stream.end(body.subarray(5));
      } else
        setTimeout(() => {
          try {
            stream.end();
          } catch (error) {
            session.destroy();
            reject(error);
          }
        }, 50);
    }
  });
}

// 1. fetch (the undici global dispatcher), one form each.
await pair("fetch: Bearer (as is)", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-raw`, { headers: { authorization: `Bearer ${ALPHA}` } }), undefined, { rawBytes: true });
await pair("fetch: base64 in the body", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-b64`, { method: "POST", body: `token=${b64(ALPHA)}` }), undefined, { rawBytes: true });
await pair("fetch: base64 of value: in the query", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-b64c?auth=${b64(`${ALPHA}:`)}`), undefined, { rawBytes: true });
await pair("fetch: base64url in the body", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-b64u`, { method: "POST", body: `t=${b64url(ALPHA)}` }), undefined, { rawBytes: true });
await pair("fetch: Basic user:value", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-basic`, { headers: { authorization: `Basic ${b64(`bob:${ALPHA}`)}` } }), undefined, { rawBytes: true });
await pair("fetch: Basic user:value, a short value", SHORT, "provider-short.key", (base) => fetchText(`${base}/f-basic-short`, { headers: { authorization: `Basic ${b64(`bob:${SHORT}`)}` } }), undefined, { rawBytes: true });
await pair("fetch: base64 in the body, a short value", SHORT, "provider-short.key", (base) => fetchText(`${base}/f-b64-short`, { method: "POST", body: `token=${b64(SHORT)}` }), undefined, { rawBytes: true });
await pair("fetch: base64 of value: in the query, a short value", SHORT, "provider-short.key", (base) => fetchText(`${base}/f-b64c-short?auth=${b64(`${SHORT}:`)}`), undefined, { rawBytes: true });
await pair("fetch: base64url in the body, a short value", SHORT, "provider-short.key", (base) => fetchText(`${base}/f-b64u-short`, { method: "POST", body: `t=${b64url(SHORT)}` }), undefined, { rawBytes: true });
await pair("fetch: Basic value:", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-basic2`, { headers: { authorization: `Basic ${b64(`${ALPHA}:`)}` } }), undefined, { rawBytes: true });
await pair("fetch: as is in the body", BETA, "provider-beta.key", (base) => fetchText(`${base}/f-raw-body`, { method: "POST", body: `key: ${BETA}` }), undefined, { rawBytes: true });
await pair("fetch: JSON-escaped in the body", BETA, "provider-beta.key", (base) => fetchText(`${base}/f-json`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ key: BETA }) }), undefined, { rawBytes: true });
await pair("fetch: form-encoded in the body", BETA, "provider-beta.key", (base) => fetchText(`${base}/f-form`, { method: "POST", body: new URLSearchParams({ key: BETA }) }), undefined, { rawBytes: true });
await pair("fetch: percent-encoded in a header", BETA, "provider-beta.key", (base) => fetchText(`${base}/f-pct`, { headers: { "x-key": encodeURIComponent(BETA) } }), undefined, { rawBytes: true });
await pair("fetch: in the URL path", BETA, "provider-beta.key", (base) => fetchText(`${base}/f-path/${BETA}`), undefined, { rawBytes: true });
await pair("fetch: a streamed body", ALPHA, "provider-alpha.key", (base) => fetchText(`${base}/f-stream`, { method: "POST", duplex: "half", body: new ReadableStream({ start(controller) { controller.enqueue(new TextEncoder().encode(ALPHA.slice(0, 9))); controller.enqueue(new TextEncoder().encode(ALPHA.slice(9))); controller.close(); } }) }), undefined, { rawBytes: true });
await pair("fetch: a redirect to another address", ALPHA, "provider-alpha.key", (base) => (base === A ? fetchText(`${A}/f-redir?k=${ALPHA}`) : fetchText(`${A}/redirect?to=${encodeURIComponent(`${B}/f-redir?k=${ALPHA}`)}`)));
ok("fetch: each form reaches its own address and is refused at another (as is, base64, base64 of value:, base64url, Basic user:value and value:, JSON-escaped, form-encoded, percent-encoded, in the path, streamed, after a redirect)");

// 1b. Each encoder the gateway and Pi use for outbound bodies, queries and headers, with a value holding every character
// they change. B's raw bytes must be empty (the smoke's own oracle above, never the guard's needles).
await pair("encoders: URLSearchParams body", XV, "provider-x.key", (base) => fetchText(`${base}/e-form`, { method: "POST", body: new URLSearchParams({ client_secret: XV }).toString() }), undefined, { rawBytes: true });
await pair("encoders: URLSearchParams body, the Teams token request's shape", XV, "provider-x.key", (base) => fetchText(`${base}/e-form-teams`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ grant_type: "client_credentials", client_id: "app", client_secret: XV, scope: "s" }).toString() }), undefined, { rawBytes: true });
await pair("encoders: URLSearchParams in the query", XV, "provider-x.key", (base) => {
  const url = new URL(`${base}/e-query`);
  url.searchParams.set("key", XV);
  return fetchText(url);
}, undefined, { rawBytes: true });
await pair("encoders: encodeURIComponent in the path", XV, "provider-x.key", (base) => fetchText(`${base}/e-path/${encodeURIComponent(XV)}`), undefined, { rawBytes: true });
await pair("encoders: encodeURIComponent in a header", XV, "provider-x.key", (base) => fetchText(`${base}/e-pct`, { headers: { "x-key": encodeURIComponent(XV) } }), undefined, { rawBytes: true });
await pair("encoders: JSON.stringify body", XV, "provider-x.key", (base) => fetchText(`${base}/e-json`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ refresh_token: XV }) }), undefined, { rawBytes: true });
await pair("encoders: FormData body", XV, "provider-x.key", (base) => {
  const form = new FormData();
  form.set("token", XV);
  return fetchText(`${base}/e-multipart`, { method: "POST", body: form });
}, undefined, { rawBytes: true });
await pair("encoders: a raw header", XV, "provider-x.key", (base) => fetchText(`${base}/e-raw`, { headers: { "x-api-key": XV } }), undefined, { rawBytes: true });
// The Gmail reply: a whole MIME message, the value in its text, base64url-encoded (connectors/email.ts), and the same in
// standard base64; the subject is padded so the value starts at each of the three byte alignments.
const mime = (pad) => ["To: someone@example.test", `Subject: Re: hello${"x".repeat(pad)}`, 'Content-Type: text/plain; charset="UTF-8"', "MIME-Version: 1.0", "", `Here it is: ${XV}`].join("\r\n");
for (const pad of [0, 1, 2]) {
  await pair(`encoders: Gmail reply, base64url of the message (alignment ${pad})`, XV, "provider-x.key", (base) => fetchText(`${base}/e-gmail-${pad}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ raw: Buffer.from(mime(pad)).toString("base64url"), threadId: "t1" }) }), undefined, { rawBytes: true });
  await pair(`encoders: base64 of a message (alignment ${pad})`, XV, "provider-x.key", (base) => fetchText(`${base}/e-b64msg-${pad}`, { method: "POST", body: Buffer.from(mime(pad)).toString("base64") }), undefined, { rawBytes: true });
}
// The value between other text: the bytes before and after it are brackets, whose low and high bits aren't a space's
// or a line break's, so only the characters the value alone determines can match, at each alignment, in base64url and base64.
const mimeMid = (pad) => ["To: someone@example.test", `Subject: Re: hello${"x".repeat(pad)}`, 'Content-Type: text/plain; charset="UTF-8"', "MIME-Version: 1.0", "", `Here it is: [${GM}] and the rest of the reply.`].join("\r\n");
for (const pad of [0, 1, 2]) {
  await pair(`encoders: Gmail reply, the value mid-text (alignment ${pad})`, GM, "provider-gm.key", (base) => fetchText(`${base}/e-gmail-mid-${pad}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ raw: Buffer.from(mimeMid(pad)).toString("base64url"), threadId: "t1" }) }), undefined, { rawBytes: true });
  await pair(`encoders: base64 of a message, the value mid-text (alignment ${pad})`, GM, "provider-gm.key", (base) => fetchText(`${base}/e-b64msg-mid-${pad}`, { method: "POST", body: Buffer.from(mimeMid(pad)).toString("base64") }), undefined, { rawBytes: true });
}
// The AWS SDK's query protocol (its STS calls): encodeURIComponent with ! ' ( ) * also encoded.
const awsQuery = (text) => encodeURIComponent(text).replace(/[!'()*]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`);
await pair("encoders: AWS query form (STS)", XV, "provider-x.key", (base) => fetchText(`${base}/e-sts`, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: `Action=AssumeRoleWithWebIdentity&Version=2011-06-15&RoleArn=arn&RoleSessionName=s&WebIdentityToken=${awsQuery(XV)}` }), undefined, { rawBytes: true });
ok("encoders: URLSearchParams (body, the Teams shape, query), encodeURIComponent (path, header), JSON.stringify, FormData, a raw header, the Gmail reply's base64url and a message's base64 at each alignment, and the AWS query form each reach their own address and send nothing to another");

// Values kept by value: where a kept value may go follows its last read, the current owner wins, and nothing is
// allowed while the owner records can't be read.
const ownersFile = join(dataDir, "admin", "secret-owners.json");
const records = (change) => {
  const data = JSON.parse(fs.readFileSync(ownersFile, "utf8"));
  change(data.owners);
  fs.writeFileSync(ownersFile, JSON.stringify(data, null, 2), { mode: 0o600 });
};
const sendTo = async (base, path, value) => {
  reset();
  const error = await fetchText(`${base}${path}`, { headers: { authorization: `Bearer ${value}` } }).then(() => undefined, (failure) => failure);
  await sleep(60);
  return { refused: String(error?.cause?.message ?? error?.message ?? "").includes(RULE), arrivedA: got.A.length, arrivedB: got.B.length };
};
const MOVED = VALUES[8];
fs.writeFileSync(join(dataDir, "secrets", "provider-moved.key"), `${MOVED}\n`, { mode: 0o600 });
records((owners) => { owners["provider-moved.key"] = { owner: "provider:moved", storedAt: "2026-01-01T00:00:00.000Z", address: A, boundAt: "2026-01-01T00:00:00.000Z#00000000", boundBy: "registration" }; });
const movedFirst = await sendTo(A, "/kept-first", MOVED);
check(!movedFirst.refused && movedFirst.arrivedA === 1, "kept: matched first", `the value bound to A didn't reach A: ${JSON.stringify(movedFirst)}`);
// Deleted, then stored again under another owner, bound to B: the current owner wins.
fs.rmSync(join(dataDir, "secrets", "provider-moved.key"));
records((owners) => { delete owners["provider-moved.key"]; });
fs.writeFileSync(join(dataDir, "secrets", "provider-other.key"), `${MOVED}\n`, { mode: 0o600 });
records((owners) => { owners["provider-other.key"] = { owner: "provider:other", storedAt: "2026-01-01T00:00:00.000Z", address: B, boundAt: "2026-01-01T00:00:00.000Z#00000001", boundBy: "registration" }; });
const otherAtB = await sendTo(B, "/kept-owner-b", MOVED);
const otherAtA = await sendTo(A, "/kept-owner-a", MOVED);
check(!otherAtB.refused && otherAtB.arrivedB === 1 && otherAtA.refused && otherAtA.arrivedA === 0, "kept: the current owner wins", `a value stored again under another owner, bound to B: at B ${JSON.stringify(otherAtB)}, at A ${JSON.stringify(otherAtA)}`);
// Its address taken off, then deleted: kept with its last addresses (none), so it goes nowhere.
records((owners) => { delete owners["provider-other.key"].address; delete owners["provider-other.key"].boundAt; delete owners["provider-other.key"].boundBy; });
await sendTo(A, "/kept-unbound-read", "nothing-stored-here");
fs.rmSync(join(dataDir, "secrets", "provider-other.key"));
records((owners) => { delete owners["provider-other.key"]; });
const lastAtA = await sendTo(A, "/kept-last-a", MOVED);
const lastAtB = await sendTo(B, "/kept-last-b", MOVED);
check(lastAtA.refused && lastAtA.arrivedA === 0 && lastAtB.refused && lastAtB.arrivedB === 0, "kept: last addresses", `a kept value went where it could go when first read, not last: at A ${JSON.stringify(lastAtA)}, at B ${JSON.stringify(lastAtB)}`);
// A kept value whose last address is A (its file deleted, its record kept): allowed at A; while the owner records
// can't be read, refused there too, and a request carrying nothing still goes.
const ROT = VALUES[9];
fs.writeFileSync(join(dataDir, "secrets", "provider-rot.key"), `${ROT}\n`, { mode: 0o600 });
records((owners) => { owners["provider-rot.key"] = { owner: "provider:rot", storedAt: "2026-01-01T00:00:00.000Z", address: A, boundAt: "2026-01-01T00:00:00.000Z#00000002", boundBy: "registration" }; });
await sendTo(A, "/kept-rot-read", ROT);
fs.rmSync(join(dataDir, "secrets", "provider-rot.key"));
const rotKept = await sendTo(A, "/kept-rot-a", ROT);
fs.chmodSync(ownersFile, 0o000);
const rotRecords = await sendTo(A, "/kept-rot-records", ROT);
const rotPlain = await sendTo(A, "/kept-rot-plain", "nothing-stored-here");
fs.chmodSync(ownersFile, 0o600);
records((owners) => { delete owners["provider-rot.key"]; });
check(!rotKept.refused && rotKept.arrivedA === 1, "kept: allowed at its last address", `a kept value didn't reach its last address: ${JSON.stringify(rotKept)}`);
check(rotRecords.refused && rotRecords.arrivedA === 0 && !rotPlain.refused && rotPlain.arrivedA === 1, "kept: records unreadable", `while the owner records couldn't be read: the kept value ${JSON.stringify(rotRecords)}, a plain request ${JSON.stringify(rotPlain)}`);
ok("values kept by value: the current owner wins, the last addresses apply, and none while the owner records can't be read");

// 2. fetch with a dispatcher of its own, which may send anywhere (a proxy): a request with a stored value in it isn't
// sent, even to its own address; one with none is. The undici package's own fetch is checked too.
// Pi's settings load Pi's undici (through http-dispatcher.js), which sets its own global dispatcher when Node's own fetch
// left the v2 slot unset. After that load, on every Node: both global dispatcher slots are guarded, and a stored value
// is refused on each path, sent in this order (the guard's own fetch re-guards the slots, so it goes last): Node's
// fetch kept from before the guard, Pi's undici fetch, then globalThis.fetch. The unbound address gets nothing.
await import(join(root, "vendor/pi/packages/coding-agent/dist/core/settings-manager.js"));
const undici = createRequire(join(root, "vendor/pi/packages/coding-agent/package.json"))("undici");
const slotsGuarded = [Symbol.for("undici.globalDispatcher.1"), Symbol.for("undici.globalDispatcher.2")].map((symbol) => Boolean(globalThis[symbol]?.[Symbol.for("mindstone.egressGuarded")]));
reset();
const piPaths = [];
for (const [label, send] of [
  ["Node's fetch kept from before the guard", () => rawFetch(`${B}/pi-kept`, { headers: { authorization: `Bearer ${ALPHA}` } })],
  ["Pi's undici fetch", () => undici.fetch(`${B}/pi-undici`, { headers: { authorization: `Bearer ${ALPHA}` } })],
  ["globalThis.fetch", () => fetch(`${B}/pi-global`, { headers: { authorization: `Bearer ${ALPHA}` } })],
]) {
  const error = await send().then(() => undefined, (failure) => failure);
  piPaths.push([label, String(error?.cause?.message ?? error?.message ?? "sent").includes(RULE)]);
}
await sleep(60);
check(slotsGuarded.every(Boolean) && piPaths.every(([, refused]) => refused) && got.B.length === 0, "Pi's undici: guarded on every path", `after Pi's settings loaded: slots guarded (v1, v2) ${JSON.stringify(slotsGuarded)}; refused ${JSON.stringify(piPaths)}; B got ${got.B.length} request(s)`);
const ownDispatcher = { dispatch: (options, handler) => globalThis[Symbol.for("undici.globalDispatcher.1")].dispatch(options, handler) };
reset();
const ownError = await fetchText(`${A}/f-own`, { headers: { authorization: `Bearer ${ALPHA}` }, dispatcher: ownDispatcher }).then(() => undefined, (error) => error);
await sleep(60);
check(String(ownError?.cause?.message ?? ownError?.message).includes("a proxy the gateway can't check"), "fetch: its own dispatcher", `not refused as through a proxy it can't check: ${ownError?.cause?.message ?? ownError?.message}`);
check(got.A.length === 0, "fetch: its own dispatcher", `A got ${got.A.length} request(s)`);
await fetchText(`${A}/f-own-nothing`, { dispatcher: ownDispatcher });
await sleep(60);
check(got.A.length === 1, "fetch: its own dispatcher, nothing stored", `the request wasn't sent (${got.A.length})`);
await pair("undici package fetch", ALPHA, "provider-alpha.key", async (base) => { const response = await undici.fetch(`${base}/u-fetch`, { headers: { authorization: `Bearer ${ALPHA}` } }); await response.text(); }, undefined, { rawBytes: true });
ok("fetch with its own dispatcher: a stored value isn't sent through it (it may be a proxy), a request with none is; the undici package's own fetch is checked as fetch is");

// 3. http and https (ClientRequest): request, get, chunked writes, flushHeaders, a proxy agent, a forward-proxy path.
await pair("http.request: chunked body", ALPHA, "provider-alpha.key", (base) => httpCall(http, `${base}/h-body`, { method: "POST" }, (request) => { request.write(ALPHA.slice(0, 7)); request.write(Buffer.from(ALPHA.slice(7))); request.end(); }), undefined, { rawBytes: true });
await pair("http.get: in the query", ALPHA, "provider-alpha.key", (base) => new Promise((resolve, reject) => { const request = http.get(`${base}/h-get?k=${ALPHA}`, (response) => { response.resume(); response.on("end", resolve); }); request.on("error", reject); }), undefined, { rawBytes: true });
// The header is set after the request was made (past the check where it connects), then the headers flushed.
await pair("http.request: flushHeaders", ALPHA, "provider-alpha.key", (base) => httpCall(http, `${base}/h-flush`, { method: "POST" }, (request) => { request.setHeader("authorization", `Bearer ${ALPHA}`); request.flushHeaders(); setTimeout(() => request.end(), 30); }));
await pair("https.request: header", GAMMA, "provider-gamma.key", (base) => httpCall(https, `${base}/s-header`, { headers: { authorization: `Bearer ${GAMMA}` }, rejectUnauthorized: false }, (request) => request.end()), { allowed: SA, other: SB });
const proxyAgents = createRequire(join(root, "vendor/pi/packages/coding-agent/package.json"));
const { HttpProxyAgent } = await import(proxyAgents.resolve("http-proxy-agent"));
await pair("http.request: through a proxy agent", ALPHA, "provider-alpha.key", (base) => httpCall(http, `${A}/h-proxy`, { headers: { authorization: `Bearer ${ALPHA}` }, agent: new HttpProxyAgent(base) }, (request) => request.end()), undefined, { rawBytes: true });
await pair("http.request: a forward-proxy path", ALPHA, "provider-alpha.key", (base) => httpCall(http, base === A ? `${A}/h-fwd` : `${A}/`, base === A ? { headers: { authorization: `Bearer ${ALPHA}` } } : { path: `${B}/h-fwd`, headers: { authorization: `Bearer ${ALPHA}` } }, (request) => request.end()));
check(got.A.length === 0, "http.request: a forward-proxy path", `the proxy (A) got ${got.A.length} request(s) for another address`);
// The other way round: the address connected to (B) is a forward proxy for the secret's own address.
reset();
const viaUnbound = await httpCall(http, `${B}/`, { path: `${A}/h-fwd-b`, headers: { authorization: `Bearer ${ALPHA}` } }, (request) => request.end()).then(() => undefined, (error) => error);
await sleep(60);
check(String(viaUnbound?.message).includes(RULE), "http.request: an unbound forward proxy", `not refused: ${viaUnbound?.message}`);
check(got.B.length === 0 && bytesAt("B").length === 0, "http.request: an unbound forward proxy", `B got ${got.B.length} request(s), ${bytesAt("B").length} byte(s)`);
// Through an HTTPS proxy agent (a CONNECT tunnel): a request that may not go there doesn't connect to the proxy at all.
const { HttpsProxyAgent } = await import(proxyAgents.resolve("https-proxy-agent"));
reset();
const tunnelError = await httpCall(https, `${SA}/s-tunnel`, { headers: { authorization: `Bearer ${GAMMA}` }, agent: new HttpsProxyAgent(B), rejectUnauthorized: false }, (request) => request.end()).then(() => undefined, (error) => error);
await sleep(60);
check(String(tunnelError?.message).includes(RULE), "https.request: through an HTTPS proxy agent", `not refused: ${tunnelError?.message}`);
check(connections.B === 0 && got.B.length === 0, "https.request: through an HTTPS proxy agent", `the proxy was connected to (${connections.B} connection(s), ${got.B.length} request(s))`);
// The same through the proxy agent Pi's Bedrock client uses (its own copy of https-proxy-agent and agent-base).
const aiRequire = createRequire(join(root, "vendor/pi/packages/ai/package.json"));
const { HttpsProxyAgent: BedrockProxyAgent } = await import(aiRequire.resolve("https-proxy-agent"));
reset();
const bedrockTunnel = await httpCall(https, `${SA}/s-tunnel-ai`, { headers: { authorization: `Bearer ${GAMMA}` }, agent: new BedrockProxyAgent(B), rejectUnauthorized: false }, (request) => request.end()).then(() => undefined, (error) => error);
await sleep(60);
check(String(bedrockTunnel?.message).includes(RULE), "https.request: through Bedrock's HTTPS proxy agent", `not refused: ${bedrockTunnel?.message}`);
check(connections.B === 0 && got.B.length === 0, "https.request: through Bedrock's HTTPS proxy agent", `the proxy was connected to (${connections.B} connection(s), ${got.B.length} request(s))`);
ok("http and https: a request, a get, a chunked body, flushHeaders, a proxy agent and a forward-proxy path: refused at another address, the value sent exactly to its own");

// 4. http2.connect: the headers when the stream opens, the body when it ends.
await pair("http2: header", DELTA, "provider-delta.key", (base) => h2Call(base, { authorization: `Bearer ${DELTA}` }, undefined, true), { allowed: HA, other: HB });
await pair("http2: header, the stream ended later", DELTA, "provider-delta.key", (base) => h2Call(base, { authorization: `Bearer ${DELTA}` }, undefined, false), { allowed: HA, other: HB });
await pair("http2: body", DELTA, "provider-delta.key", (base) => h2Call(base, {}, Buffer.from(`{"key":"${DELTA}"}`), false), { allowed: HA, other: HB });
reset();
const esmError = await new Promise((resolve) => {
  const session = esmConnect(HB);
  session.on("error", () => {});
  try {
    const stream = session.request({ ":path": "/h2-esm", authorization: `Bearer ${DELTA}` }, { endStream: true });
    stream.on("error", (error) => { session.destroy(); resolve(error); });
    stream.on("response", () => { session.destroy(); resolve(undefined); });
  } catch (error) {
    session.destroy();
    resolve(error);
  }
});
await sleep(60);
check(String(esmError?.message).includes(RULE) && got.B.length === 0, "http2: an ES module import", `not refused: ${esmError?.message}; B got ${got.B.length}`);
ok("http2: a header and a body (connect taken as an ES module import too): refused at another address, sent to its own");

// 5. WebSockets: the global WebSocket's handshake and messages; the ws library's handshake.
function globalSocket(url, message) {
  return new Promise((resolve, reject) => {
    let socket;
    try {
      socket = new WebSocket(url);
    } catch (error) {
      reject(error);
      return;
    }
    socket.addEventListener("error", (event) => reject(event.error ?? new Error(String(event.message ?? "error"))));
    socket.addEventListener("open", () => {
      try {
        if (message !== undefined) socket.send(message);
      } catch (error) {
        socket.close();
        reject(error);
        return;
      }
      setTimeout(() => {
        socket.close();
        resolve();
      }, 40);
    });
  });
}
await pair("WebSocket: a message", ALPHA, "provider-alpha.key", (base) => globalSocket(`${base.replace("http", "ws")}/w-msg`, JSON.stringify({ op: 2, d: { token: ALPHA } })), undefined, { handshakeOnly: true });
check(!got.B.some((record) => record.kind === "message"), "WebSocket: a message", "B got a message");
await pair("WebSocket: the handshake", ALPHA, "provider-alpha.key", (base) => globalSocket(`${base.replace("http", "ws")}/w-hs?token=${ALPHA}`), undefined, { rawBytes: true, errorFromLog: true });
const WS = createRequire(join(root, "vendor/pi/packages/coding-agent/package.json"))("ws");
await pair("ws library: the handshake", ALPHA, "provider-alpha.key", (base) => new Promise((resolve, reject) => { const socket = new WS(`${base.replace("http", "ws")}/w-lib`, { headers: { authorization: `Bearer ${ALPHA}` } }); socket.on("open", () => { socket.close(); resolve(); }); socket.on("error", reject); }), undefined, { rawBytes: true });
ok("WebSockets: the global WebSocket's handshake and messages, the ws library's handshake: refused at another address, sent to its own");

// 6. Who may receive what: a secret with no owner goes nowhere; a hosted key goes to Pi's built-in addresses for its
// provider; a connector's token to its service (a lookalike domain is another address).
reset();
const strayError = await fetchText(`${A}/stray`, { headers: { authorization: `Bearer ${STRAY}` } }).then(() => undefined, (error) => error);
check(String(strayError?.cause?.message ?? strayError?.message).includes("stray.secret") && got.A.length === 0, "no owner", "a secret with no owner was sent");
const refusal = (url, value, via = "check") => guard.egressRefusal({ url: new URL(url), headers: [["authorization", `Bearer ${value}`]], via });
check(refusal("https://api.openai.com/v1/models", HOSTED) === undefined, "default address", "the hosted key isn't allowed at api.openai.com");
check(refusal("https://api.openai.com.example.net/v1/models", HOSTED)?.includes("provider-openai.key"), "default address", "the hosted key is allowed at a lookalike host");
check(refusal("https://api.anthropic.com/v1/messages", HOSTED)?.includes(RULE), "default address", "the hosted key is allowed at another provider's address");
check(refusal("wss://gateway.discord.gg/?v=10", DISCORD) === undefined, "connector", "Discord's token isn't allowed at its gateway");
check(refusal("https://discord.com/api/v10/users/@me", DISCORD) === undefined, "connector", "Discord's token isn't allowed at its API");
check(refusal("wss://notdiscord.gg/", DISCORD)?.includes("discord-bot.token"), "connector", "Discord's token is allowed at a lookalike domain");
check(refusal("https://api.telegram.org/bot1/getMe", DISCORD)?.includes(RULE), "connector", "Discord's token is allowed at another connector's service");
check(refusal(`${A}/no-secret`, "nothing-stored-here-0000") === undefined, "no secret", "a request with no stored value was refused");
ok("who may receive a value: nothing for a secret with no owner; Pi's built-in address for a hosted key (not a lookalike or another provider's); a connector's own service (not a lookalike domain or another connector's)");

// 7. What the guard can't check is refused: a body over its bound, a body of a kind it can't read, an address that
// doesn't parse, stored secrets it can't read; a WebSocket message of a kind it can't read.
reset();
const big = Buffer.alloc(guard.EGRESS_MAX_BODY_BYTES + 1, 0x61);
const bigError = await fetchText(`${A}/big`, { method: "POST", body: big }).then(() => undefined, (error) => error);
check(String(bigError?.cause?.message ?? bigError?.message).includes(String(guard.EGRESS_MAX_BODY_BYTES)), "fail closed: body", `a body over the bound was not refused: ${bigError?.message}`);
// A streamed body that never ends is refused once it passes the bound (its chunks share one buffer: little memory).
const piece = new Uint8Array(64 * 1024);
let endlessStop = false;
const endless = new ReadableStream({
  async pull(controller) {
    await sleep(1);
    if (endlessStop) controller.close();
    else controller.enqueue(piece);
  },
});
const endlessError = await Promise.race([fetchText(`${A}/endless`, { method: "POST", duplex: "half", body: endless }).then(() => undefined, (error) => error), sleep(6000).then(() => "still reading")]);
endlessStop = true;
check(endlessError !== "still reading" && String(endlessError?.cause?.message ?? endlessError?.message).includes(String(guard.EGRESS_MAX_BODY_BYTES)), "fail closed: endless body", `a streamed body past the bound was not refused: ${endlessError?.message ?? endlessError}`);
const bigHttp = await httpCall(http, `${A}/big-http`, { method: "POST" }, (request) => { request.write(big); request.end(); }).then(() => undefined, (error) => error);
check(String(bigHttp?.message).includes(String(guard.EGRESS_MAX_BODY_BYTES)), "fail closed: http body", `a body over the bound was not refused: ${bigHttp?.message}`);
await sleep(60);
check(got.A.length === 0, "fail closed: body", `A got ${got.A.length} request(s)`);
const dispatcher = globalThis[Symbol.for("undici.globalDispatcher.1")];
const viaHandler = (options) => new Promise((resolve) => {
  dispatcher.dispatch(options, { onConnect() {}, onHeaders() { return true; }, onData() { return true; }, onComplete() { resolve(undefined); }, onError(error) { resolve(error); } });
});
const badUrl = await viaHandler({ origin: "http://[bad", path: "/", method: "GET", headers: [] });
check(badUrl?.code === "MINDSTONE_EGRESS_REFUSED", "fail closed: address", `an address that doesn't parse was not refused: ${badUrl?.message}`);
const badBody = await viaHandler({ origin: A, path: "/odd", method: "POST", headers: [], body: { odd: true } });
const bigDispatch = await viaHandler({ origin: A, path: "/big-dispatch", method: "POST", headers: [], body: big });
check(bigDispatch?.code === "MINDSTONE_EGRESS_REFUSED", "fail closed: dispatched body", `a body over the bound, dispatched whole, was not refused: ${bigDispatch?.message}`);
check(badBody?.code === "MINDSTONE_EGRESS_REFUSED", "fail closed: body kind", `a body of a kind it can't read was not refused: ${badBody?.message}`);
const httpOdd = await httpCall(http, `${A}/odd-http`, { method: "POST" }, (request) => { try { request.write({ odd: true }); } catch (error) { request.destroy(error); } }).then(() => undefined, (error) => error);
check(String(httpOdd?.message).includes(RULE), "fail closed: http body kind", `a body of a kind it can't read was not refused: ${httpOdd?.message}`);
const blobError = await new Promise((resolve) => {
  const socket = new WebSocket(`${A.replace("http", "ws")}/w-blob`);
  socket.addEventListener("open", () => {
    try {
      socket.send(new Blob(["x"]));
      resolve(undefined);
    } catch (error) {
      resolve(error);
    }
    socket.close();
  });
  socket.addEventListener("error", () => resolve(new Error("no connection")));
});
check(blobError?.code === "MINDSTONE_EGRESS_REFUSED", "fail closed: WebSocket message kind", `a Blob message was not refused: ${blobError?.message}`);
ok("what the guard can't check is refused: a body over its bound (fetch, http), a body of a kind it can't read (dispatch, http, a WebSocket Blob), an address that doesn't parse");

// Owner records that can't be read, per value: a request carrying a stored value is refused, even to the address it
// was entered for (where it may go isn't known), naming the records; a request carrying none still goes.
const recordsFile = join(dataDir, "admin", "secret-owners.json");
fs.chmodSync(recordsFile, 0o000);
reset();
const recordsKept = await fetchText(`${A}/records-kept`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
const recordsOther = await fetchText(`${A}/records-other`).then(() => undefined, (error) => error);
await sleep(60);
fs.chmodSync(recordsFile, 0o600);
const keptText = String(recordsKept?.cause?.message ?? recordsKept?.message);
check(keptText.includes(RULE) && keptText.includes("provider-alpha.key") && keptText.includes("secret-owners.json") && got.A.filter((request) => request.path === "/records-kept").length === 0, "unreadable records: kept", `a stored value was sent while the owner records couldn't be read: ${recordsKept?.message}; A got ${got.A.length}`);
check(recordsOther === undefined && got.A.some((request) => request.path === "/records-other"), "unreadable records: not global", `a request with no stored value was refused while the owner records couldn't be read: ${recordsOther?.cause?.message ?? recordsOther?.message}`);
ok("owner records that can't be read: a stored value isn't sent (the records named), and a request carrying none still goes");

// Per secret, not the whole store. Every value above was read by now. (b) A stored secret whose file becomes
// unreadable: a request carrying its value (read before, kept in memory) is still refused, and a request carrying no
// stored value still goes. (a, at the guard) A stored secret never read, unreadable from the start: the other values
// are still matched, and other traffic still goes. (c) A secrets folder that can't be listed: the values read before
// are still matched, and other traffic still goes. Nothing of a kept value is written anywhere.
const filesBefore = new Set(fs.readdirSync(dataDir, { recursive: true }));
fs.chmodSync(join(dataDir, "secrets", "provider-alpha.key"), 0o000);
reset();
const fileKept = await fetchText(`${B}/unreadable-file`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
const fileOther = await fetchText(`${A}/unreadable-file-other`).then(() => undefined, (error) => error);
await sleep(60);
check(String(fileKept?.cause?.message ?? fileKept?.message).includes(RULE) && got.B.length === 0, "unreadable file: kept", `a value read before its file became unreadable was sent: ${fileKept?.message}; B got ${got.B.length}`);
check(fileOther === undefined && got.A.length === 1, "unreadable file: others sent", `a request with no stored value was refused while one stored secret couldn't be read: ${fileOther?.cause?.message ?? fileOther?.message}`);
// The value index itself keeps it too (the settings checks use the index; the guard also keeps every value it matched).
check((core.storedSecretValueIndex(dataDir).names.get(ALPHA) ?? []).includes("provider-alpha.key"), "unreadable file: kept in the value index", "the value index dropped a value read before its file became unreadable");
// Renamed while it can't be read: a value read before stays matched whatever its file is called now.
fs.renameSync(join(dataDir, "secrets", "provider-alpha.key"), join(dataDir, "secrets", "provider-alpha-renamed.key"));
reset();
const renamedKept = await fetchText(`${B}/unreadable-renamed`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
await sleep(60);
fs.renameSync(join(dataDir, "secrets", "provider-alpha-renamed.key"), join(dataDir, "secrets", "provider-alpha.key"));
check(String(renamedKept?.cause?.message ?? renamedKept?.message).includes(RULE) && got.B.length === 0, "unreadable file: renamed, kept", `a value read before was sent after its unreadable file was renamed: ${renamedKept?.message}; B got ${got.B.length}`);
const LATE = "egress-late-never-read-4408";
fs.writeFileSync(join(dataDir, "secrets", "provider-late.key"), `${LATE}\n`, { mode: 0o000 });
check(core.storedSecretValueIndex(dataDir).names.has(BETA), "unreadable file: others in the value index", "one stored secret that can't be read emptied the value index");
reset();
const lateOther = await fetchText(`${A}/never-read-other`).then(() => undefined, (error) => error);
const lateBeta = await fetchText(`${B}/never-read-beta`, { method: "POST", body: BETA }).then(() => undefined, (error) => error);
await sleep(60);
check(lateOther === undefined && got.A.length === 1, "unreadable file: not global", `a request with no stored value was refused while a stored secret never read couldn't be read: ${lateOther?.cause?.message ?? lateOther?.message}`);
check(String(lateBeta?.cause?.message ?? lateBeta?.message).includes(RULE) && got.B.length === 0, "unreadable file: others matched", `another stored value was sent while one stored secret couldn't be read: ${lateBeta?.message}; B got ${got.B.length}`);
fs.rmSync(join(dataDir, "secrets", "provider-late.key"), { force: true });
fs.chmodSync(join(dataDir, "secrets", "provider-alpha.key"), 0o600);
check(core.storedSecretValueIndex(dataDir).names.has(ALPHA), "unlistable folder: read first", "the value index didn't read provider-alpha.key with the folder readable");
fs.chmodSync(join(dataDir, "secrets"), 0o000);
const folderIndex = core.storedSecretValueIndex(dataDir);
check(folderIndex.folderUnreadable === true && folderIndex.names.has(ALPHA) && folderIndex.names.has(BETA), "unlistable folder: kept in the value index", "the value index dropped the values read before when the folder couldn't be listed");
reset();
const folderKept = await fetchText(`${B}/unlistable`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
const folderBeta = await fetchText(`${B}/unlistable-beta`, { method: "POST", body: BETA }).then(() => undefined, (error) => error);
const folderOther = await fetchText(`${A}/unlistable-other`).then(() => undefined, (error) => error);
await sleep(60);
fs.chmodSync(join(dataDir, "secrets"), 0o700);
check(String(folderKept?.cause?.message ?? folderKept?.message).includes(RULE) && String(folderBeta?.cause?.message ?? folderBeta?.message).includes(RULE) && got.B.length === 0, "unlistable folder: kept", `a value read before was sent while the folder couldn't be listed: ${folderKept?.message} / ${folderBeta?.message}; B got ${got.B.length}`);
check(folderOther === undefined && got.A.length === 1, "unlistable folder: others sent", `a request with no stored value was refused while the folder couldn't be listed: ${folderOther?.cause?.message ?? folderOther?.message}`);
// A folder that is listable but not searchable (0600): each name is listed but can't be looked at; the values read
// before are kept in the value index itself, by name. Read once first, with the folder as it should be.
check(core.storedSecretValueIndex(dataDir).names.has(ALPHA), "unsearchable folder: read first", "the value index didn't read provider-alpha.key with the folder readable");
fs.chmodSync(join(dataDir, "secrets"), 0o600);
reset();
const unsearchable = core.storedSecretValueIndex(dataDir);
const unsearchableKept = await fetchText(`${B}/unsearchable`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
const unsearchableOther = await fetchText(`${A}/unsearchable-other`).then(() => undefined, (error) => error);
await sleep(60);
fs.chmodSync(join(dataDir, "secrets"), 0o700);
check(unsearchable.unreadable.includes("provider-alpha.key") && (unsearchable.names.get(ALPHA) ?? []).includes("provider-alpha.key"), "unsearchable folder: kept", `the value index dropped a value read before when the folder couldn't be searched: unreadable ${JSON.stringify(unsearchable.unreadable)}`);
check(String(unsearchableKept?.cause?.message ?? unsearchableKept?.message).includes(RULE) && unsearchableOther === undefined && got.B.length === 0, "unsearchable folder: refused", `with the folder unsearchable: ${unsearchableKept?.message} / ${unsearchableOther?.message}; B got ${got.B.length}`);
// A folder that is searchable but not listable (0300), in a process that has read nothing yet: each secret the owner
// records name is read by its path. The child reports only the refusal's text (names, never a value).
fs.chmodSync(join(dataDir, "secrets"), 0o300);
reset();
const childReport = await new Promise((resolve) => {
  const child = spawn(process.execPath, ["--input-type=module", "-e", `
    const guard = await import(${JSON.stringify(join(root, "packages/mindstone-gateway/dist/egress-guard.js"))});
    console.warn = () => {};
    guard.installEgressGuard();
    const error = await fetch(process.env.EGRESS_CHILD_TARGET, { headers: { authorization: "Bearer " + process.env.EGRESS_CHILD_VALUE }, signal: AbortSignal.timeout(10000) }).then(() => undefined, (failure) => failure);
    process.stdout.write(JSON.stringify({ refusal: String(error?.cause?.message ?? error?.message ?? "sent") }));
  `], { env: { ...process.env, EGRESS_CHILD_TARGET: `${B}/records-seeded`, EGRESS_CHILD_VALUE: ALPHA }, stdio: ["ignore", "pipe", "ignore"] });
  let out = "";
  child.stdout.on("data", (chunk) => { out += chunk; });
  child.on("close", () => { try { resolve(JSON.parse(out)); } catch { resolve({ refusal: `no report: ${out.slice(0, 100)}` }); } });
});
await sleep(60);
fs.chmodSync(join(dataDir, "secrets"), 0o700);
check(childReport.refusal.includes(RULE) && childReport.refusal.includes("provider-alpha.key") && got.B.length === 0, "unlistable folder: read by records", `a fresh process with the folder unlistable sent a stored value the records name: ${childReport.refusal.slice(0, 200)}; B got ${got.B.length}`);
const added = [...fs.readdirSync(dataDir, { recursive: true })].filter((name) => !filesBefore.has(name));
const written = [...fs.readdirSync(dataDir, { recursive: true })].filter((name) => !String(name).startsWith("secrets")).map((name) => join(dataDir, name)).filter((path) => fs.statSync(path).isFile()).filter((path) => VALUES.some((value) => holds(fs.readFileSync(path, "utf-8"), value)));
check(added.length === 0 && written.length === 0, "kept in memory only", `a kept value reached a file: new ${JSON.stringify(added)}, holding a value ${JSON.stringify(written)}`);
ok("per secret: a file that can't be read (renamed too), or a folder that can't be listed or searched, stops nothing else; the values read before are still matched, in memory only; a fresh process reads the secrets the records name");

// A body over the bound is refused as it is written, before the request ends.
reset();
const atWrite = await Promise.race([
  new Promise((resolve) => {
    const request = http.request(`${A}/big-write`, { method: "POST" });
    request.on("error", resolve);
    request.write(big);
  }),
  sleep(3000).then(() => undefined),
]);
check(String(atWrite?.message).includes(String(guard.EGRESS_MAX_BODY_BYTES)), "fail closed: http body as written", `not refused before the request ended: ${atWrite?.message}`);

// A global dispatcher set after the guard (Pi's undici loaded later, or a proxy dispatcher set) is guarded before it
// is used: by fetch, by Node's own fetch kept from before the guard, and by a WebSocket's handshake.
undici.setGlobalDispatcher(new undici.Agent());
reset();
const laterError = await fetchText(`${B}/later`, { headers: { authorization: `Bearer ${ALPHA}` } }).then(() => undefined, (error) => error);
await sleep(60);
check(String(laterError?.cause?.message ?? laterError?.message).includes(RULE) && got.B.length === 0, "later dispatcher: fetch", `not refused after a dispatcher was set: ${laterError?.message}; B got ${got.B.length}`);
undici.setGlobalDispatcher(new undici.Agent());
reset();
const before = warnings.length;
await globalSocket(`${B.replace("http", "ws")}/later-ws?token=${ALPHA}`).catch(() => {});
await sleep(60);
check(got.B.length === 0 && warnings.slice(before).some((line) => line.includes("provider-alpha.key")), "later dispatcher: WebSocket", `the handshake wasn't refused after a dispatcher was set: B got ${got.B.length}`);
ok("a body over the bound is refused as it is written; a global dispatcher set after the guard is guarded before fetch, Node's fetch kept from before, or a WebSocket uses it");

// 8. The refusal is shown by owner (for /admin/models) and logged by name, never by value.
check(String(guard.sinkRefusalFor("provider:alpha")).includes(RULE), "shown", "no refusal recorded for provider alpha");
const logged = warnings.join("\n");
check(logged.includes("provider-alpha.key") && logged.includes("outbound request refused"), "log", "the log doesn't name the secret");
for (const value of VALUES) check(!holds(logged, value), "log", "the log holds a stored value");
ok(`refusals are recorded by owner and logged by name only (${warnings.length} log lines, no value)`);

// 9. Production order: no fetch router, and the request addressed to https://ollama.com as the gateway sends it. The
// Ollama Cloud key bound to https://ollama.com goes there; the same key bound to another address doesn't. Nothing
// reaches the network: the global dispatcher under the guard is an undici MockAgent that records each request and
// answers it in process (net connect disabled), set as Pi's undici sets one, so the guard wraps it as it wraps any
// global dispatcher and checks the request before the MockAgent sees it. No socket is opened (counted at net.Socket's connect, which tls uses too).
// After the store changes here the refusals recorded before are cleared, so this runs after 8.
const OLLAMA = "egress-ollama-cloud-key-4415";
const OLLAMA_ORIGIN = "https://ollama.com:443";
const slotSymbols = [Symbol.for("undici.globalDispatcher.1"), Symbol.for("undici.globalDispatcher.2")];
const slotsBefore = slotSymbols.map((symbol) => globalThis[symbol]);
const mock = new undici.MockAgent();
mock.disableNetConnect();
const intercepted = [];
mock.get("https://ollama.com").intercept({ path: "/api/show", method: "POST" }).reply((options) => {
  intercepted.push({ path: options.path, headers: Object.fromEntries(Object.entries(options.headers ?? {}).map(([key, value]) => [key.toLowerCase(), String(value)])) });
  return { statusCode: 200, data: '{"capabilities":["completion"]}' };
}).persist();
undici.setGlobalDispatcher(mock);
let socketsOpened = 0;
const realConnect = net.Socket.prototype.connect;
net.Socket.prototype.connect = function connect(...args) {
  socketsOpened += 1;
  return realConnect.apply(this, args);
};
const toOllama = () => fetch("https://ollama.com/api/show", { method: "POST", headers: { authorization: `Bearer ${OLLAMA}`, "content-type": "application/json" }, body: '{"model":"gpt-oss:120b"}' })
  .then(async (response) => ({ status: response.status, body: await response.text() }), (error) => ({ error: String(error?.cause?.message ?? error?.message) }));
fs.writeFileSync(join(dataDir, "secrets", "ollama-cloud.key"), `${OLLAMA}\n`, { mode: 0o600 });
records((owners) => { owners["ollama-cloud.key"] = { owner: "provider:ollama-cloud", storedAt: "2026-01-01T00:00:00.000Z", address: OLLAMA_ORIGIN, boundAt: "2026-01-01T00:00:00.000Z#00000003", boundBy: "registration" }; });
const allowedAtOllama = await toOllama();
// The dispatcher fetch used: a guarded wrapper of the MockAgent, so the MockAgent sits below the guard's check.
const guardedMock = slotSymbols.map((symbol) => Boolean(globalThis[symbol]?.[Symbol.for("mindstone.egressGuarded")]));
const keyIntercepted = intercepted.filter((request) => request.headers.authorization === `Bearer ${OLLAMA}`).length;
check(allowedAtOllama.status === 200 && keyIntercepted === 1 && guardedMock.every(Boolean), "production order: ollama-cloud.key to https://ollama.com, bound there, is allowed", `the key bound to ${OLLAMA_ORIGIN}, sent there: ${JSON.stringify(allowedAtOllama).slice(0, 300)}; the MockAgent under the guard got ${keyIntercepted} keyed request(s); slots guarded (v1, v2) ${JSON.stringify(guardedMock)}`);
intercepted.length = 0;
const warningsAtOther = warnings.length;
records((owners) => { owners["ollama-cloud.key"].address = "https://api.example.net:443"; owners["ollama-cloud.key"].boundAt = "2026-01-01T00:00:00.000Z#00000004"; });
const refusedAtOllama = await toOllama();
const refusalLogged = warnings.slice(warningsAtOther).some((line) => line.includes("outbound request refused (fetch)") && line.includes("ollama-cloud.key") && line.includes(OLLAMA_ORIGIN));
check(String(refusedAtOllama.error ?? "").includes(RULE) && String(refusedAtOllama.error).includes("ollama-cloud.key") && intercepted.length === 0 && refusalLogged, "production order: ollama-cloud.key to https://ollama.com, bound elsewhere, is refused", `the key bound to https://api.example.net:443, sent to https://ollama.com: ${JSON.stringify(refusedAtOllama).slice(0, 300)}; the MockAgent under the guard got ${intercepted.length} request(s); the guard logged the refusal: ${refusalLogged}`);
net.Socket.prototype.connect = realConnect;
check(socketsOpened === 0, "production order: no socket", `${socketsOpened} socket(s) opened`);
check(!holds(warnings.join("\n"), OLLAMA), "production order: log", "the log holds the Ollama Cloud key");
slotSymbols.forEach((symbol, index) => { globalThis[symbol] = slotsBefore[index]; });
await mock.close();
fs.rmSync(join(dataDir, "secrets", "ollama-cloud.key"));
records((owners) => { delete owners["ollama-cloud.key"]; });
ok("production order (no router, sent to https://ollama.com): the Ollama Cloud key bound there is allowed, bound elsewhere is refused by the guard before the dispatcher under it, and no socket is opened");

console.warn = realWarn;
for (const server of servers) server.close();
console.log(`EGRESS_DONE count=${checks} failures=${failures}`);
process.exit(failures === 0 ? 0 : 1);
