#!/usr/bin/env node
// Local stub Bot Connector for the Teams connector smoke (issue #32, design #20 stage I2).
// It plays every Microsoft endpoint the connector talks to, with the URLs swapped:
//   GET  /v1/.well-known/openidconfiguration  -> OpenID metadata (jwks_uri on this host)
//   GET  /v1/.well-known/keys                 -> a TEST JWKS (RSA key generated at start, endorsed for msteams)
//   POST /tenant/oauth2/v2.0/token            -> client-credentials token endpoint
//   POST /teams/v3/conversations/:id/activities -> serviceUrl reply endpoint
// and acts as the Bot Connector itself: it signs real RS256 JWTs and POSTs activities
// to the connector's /api/messages endpoint.
//
// No real secret is involved: the signing keys are generated per run and never written.
//
// Test controls:
//   POST /_test/send   {target, activity, jwt?: {aud, iss, exp, nbf, serviceUrl, kid, alg, rogue, none, omit}}
//                      -> signs + POSTs the activity, answers {status, body} (#786: body is the gateway's answer,
//                         parsed JSON, or null when it sent none; an invoke's card answer is here)
//   POST /_test/fail   {count}  -> fail the next N reply POSTs with HTTP 503
//   GET  /_test/sent           -> reply activities accepted (with their path + auth check); message activities only;
//                                 each with the id it was answered with (#786)
//   PUT  /teams/v3/conversations/:id/activities/:activityId -> an activity edit (#786: a card's outcome), bearer
//                                 checked like a reply; answers {id}
//   GET  /_test/edits          -> the edits accepted: {conversationId, activityId, at, body} (#786)
//   GET  /_test/typing         -> typing activities received (#784), each with its time, accepted or not
//   POST /_test/fail-typing {count} -> fail the next N typing POSTs with HTTP 503 (#784)
//   POST /_test/hold-typing {ms}    -> answer every typing POST after ms (0: at once); each is recorded when answered
//   POST /_test/files {files: {id: {status?, body?, bodyBase64?, contentType?, length?: number|"omit", location?}}}
//        -> what GET /sharepoint/<id> answers (#785): a file's bytes, a status, or a redirect (location); with
//           refuseBearer: true, 401 to any request that carries an Authorization header (#837)
//   GET  /_test/file-requests -> the file requests received: {id, host (the Host header), authorization (the header, or
//                                null), at}; never the query
//        A file request with no tempauth in its query is answered only with a file token this stub issued for that
//        host's scope (#837), as SharePoint would from March 1, 2027; anything else gets 401.
//   POST /_test/images {images: {id: {status?, body?, bodyBase64?, contentType?, length?, location?}}}
//        -> what GET /teams/v3/attachments/<id>/views/original (the Bot API's inline image, bearer required) and
//           GET /imgstore/<id> (a storage host it redirects to, no bearer) answer (#785, slice b)
//   GET  /_test/image-requests -> those requests: {id, path ("bot" or "store"), host (the Host header), authorization}
// STUB_TEAMS_TOKEN_MARK, when set, starts every issued bot token (#785: a leak row looks for it).
//   POST /_test/fail-tokens {statuses} -> fail the next token requests, one status each (#486)
//   POST /_test/hold-tokens {count} -> hold the next N token requests until released (#486
//                                        review: a start caught mid-await on its token)
//   POST /_test/release            -> answer every held token request normally
//   GET  /_test/stats          -> token requests served / refused, signing-key fetches, and (certificate mode) the
//                                 refusal reasons and the assertions accepted
//
// Token endpoints (#837): /tenant/oauth2/v2.0/token (the bot's tenant, as configured) and /<tenant GUID>/oauth2/v2.0/token
// (another tenant's). In certificate mode an assertion's aud must be the endpoint it was sent to, and a scope of
// <a files origin of this stub>/.default (127.0.0.1 or localhost) gets a file token, kept with its scope and tenant.
//   GET  /_test/token-requests -> every token request: {tenant ("tenant" or the GUID), scope, credential ("secret",
//                                 "assertion" or "none"), outcome ("bot", "file" or "refused")}; never a credential
//   GET  /_test/file-tokens    -> the file tokens issued: {token, scope, tenant}
//
// Certificate mode (#480): with STUB_TEAMS_CERT_FILE (a PEM certificate), the token endpoint plays Entra for an app
// whose credential is that certificate. It takes no client_secret, and checks the client assertion as Entra does:
// client_assertion_type, a three-part JWT, alg PS256, the x5t#S256 header the certificate's SHA-256 thumbprint, the
// PS256 signature (PSS, a 32-byte salt) against the certificate's public key, aud the token endpoint, iss and sub the app id, a jti not
// seen before, nbf not in the future, exp in the future and at most 10 minutes after nbf. Each refusal is a 401
// invalid_client, counted by reason.
//   POST /_test/cert {pem}     -> register another certificate (the app registration's credential changed)

import { createServer } from "node:http";
import { constants as cryptoConstants, createHash, createSign, generateKeyPairSync, verify as verifySignature, X509Certificate } from "node:crypto";
import { readFileSync } from "node:fs";

const PORT = Number(process.env.STUB_TEAMS_PORT ?? "19873");
const APP_ID = process.env.STUB_TEAMS_APP_ID ?? "";
const APP_PASSWORD = process.env.STUB_TEAMS_APP_PASSWORD ?? "";
const BASE = `http://127.0.0.1:${PORT}`;
const KID = "stub-key-1";
const TOKEN_PATH = "/tenant/oauth2/v2.0/token";
const ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";
const FILES_ORIGINS = [BASE, `http://localhost:${PORT}`];
const OTHER_TENANT_TOKEN_PATH = /^\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\/oauth2\/v2\.0\/token$/;
const tokenLog = [];
const fileTokens = [];
let registeredCert = process.env.STUB_TEAMS_CERT_FILE ? new X509Certificate(readFileSync(process.env.STUB_TEAMS_CERT_FILE)) : undefined;
const seenJti = new Set();
const assertionRefusals = {};
let assertionsAccepted = 0;

const signing = generateKeyPairSync("rsa", { modulusLength: 2048 });
// A second key that is NOT in the JWKS: tokens signed with it under the real kid must be refused.
const rogue = generateKeyPairSync("rsa", { modulusLength: 2048 });
const publicJwk = signing.publicKey.export({ format: "jwk" });

let issuedToken = "";
let tokenRequests = 0;
let tokenRefusals = 0;
let jwksFetches = 0;
let failNextReplies = 0;
// Start-retry smoke (#486): the statuses the next token requests fail with, in order.
let failTokenPlan = [];
// Start-retry smoke (#486 review): token requests held so a start can be caught mid-await.
let holdNextTokens = 0;
let heldTokenRequests = [];
const sent = [];
const edits = [];
const typing = [];
let files = {};
const fileRequests = [];
let images = {};
const imageRequests = [];
let failNextTyping = 0;
let holdTypingMs = 0;

function json(res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify(body));
}

async function readRaw(req) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  return Buffer.concat(chunks).toString("utf-8");
}

const b64url = (value) => Buffer.from(typeof value === "string" ? value : JSON.stringify(value)).toString("base64url");

/** Why a client assertion would be refused by Entra, or undefined when it is good (certificate mode). */
function assertionProblem(form, tokenPath = TOKEN_PATH) {
  if (form.has("client_secret")) return "client_secret sent with a certificate credential";
  if (form.get("client_assertion_type") !== ASSERTION_TYPE) return "client_assertion_type";
  const assertion = form.get("client_assertion") ?? "";
  const parts = assertion.split(".");
  if (parts.length !== 3 || parts.some((part) => !/^[A-Za-z0-9_-]+$/.test(part))) return "assertion malformed";
  let header;
  let claims;
  try {
    header = JSON.parse(Buffer.from(parts[0], "base64url").toString("utf-8"));
    claims = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf-8"));
  } catch {
    return "assertion malformed";
  }
  if (header.alg !== "PS256") return "alg";
  if (header.typ !== "JWT") return "typ";
  if (header["x5t#S256"] !== createHash("sha256").update(registeredCert.raw).digest("base64url")) return "x5t#S256";
  const signed = verifySignature("sha256", Buffer.from(`${parts[0]}.${parts[1]}`), {
    key: registeredCert.publicKey,
    padding: cryptoConstants.RSA_PKCS1_PSS_PADDING,
    // PS256's salt is the hash's length, 32 bytes (RFC 7518 §3.5), as .NET verifies it: any other salt is refused.
    saltLength: cryptoConstants.RSA_PSS_SALTLEN_DIGEST,
  }, Buffer.from(parts[2], "base64url"));
  if (!signed) return "signature";
  if (claims.aud !== `${BASE}${tokenPath}`) return "aud";
  if (claims.iss !== APP_ID) return "iss";
  if (claims.sub !== APP_ID) return "sub";
  if (typeof claims.jti !== "string" || !claims.jti) return "jti";
  if (seenJti.has(claims.jti)) return "jti replayed";
  const now = Math.floor(Date.now() / 1000);
  if (typeof claims.nbf !== "number" || claims.nbf > now + 60) return "nbf";
  if (typeof claims.exp !== "number" || claims.exp <= now) return "exp";
  if (claims.exp - claims.nbf > 600) return "lifetime";
  seenJti.add(claims.jti);
  return undefined;
}

/** One token request's answer: a planned failure, a refusal, or a token. */
function answerToken(res, form, tokenPath = TOKEN_PATH) {
  const tenant = tokenPath === TOKEN_PATH ? "tenant" : OTHER_TENANT_TOKEN_PATH.exec(tokenPath)[1];
  const entry = { tenant, scope: form.get("scope"), credential: form.has("client_secret") ? "secret" : form.has("client_assertion") ? "assertion" : "none", outcome: "refused" };
  tokenLog.push(entry);
  if (failTokenPlan.length > 0) {
    const status = failTokenPlan.shift();
    return json(res, status, { error: "temporarily_unavailable", error_description: `stub: induced HTTP ${status} failure` });
  }
  // #837: a file token, certificate mode only, for one of this stub's files origins, at any tenant's endpoint.
  const fileScope = FILES_ORIGINS.some((origin) => form.get("scope") === `${origin}/.default`);
  if (registeredCert && form.get("grant_type") === "client_credentials" && form.get("client_id") === APP_ID && fileScope) {
    const problem = assertionProblem(form, tokenPath);
    if (problem) {
      tokenRefusals += 1;
      assertionRefusals[problem] = (assertionRefusals[problem] ?? 0) + 1;
      return json(res, 401, { error: "invalid_client", error_description: `stub: client assertion refused (${problem})` });
    }
    assertionsAccepted += 1;
    const token = `stub-file-token-${tokenRequests}-${Math.random().toString(36).slice(2)}`;
    fileTokens.push({ token, scope: form.get("scope"), tenant });
    entry.outcome = "file";
    return json(res, 200, { token_type: "Bearer", expires_in: 3600, access_token: token });
  }
  // The Bot Framework token is the bot's own tenant's, at the configured endpoint only.
  if (registeredCert && tokenPath === TOKEN_PATH && form.get("grant_type") === "client_credentials" && form.get("client_id") === APP_ID && form.get("scope") === "https://api.botframework.com/.default") {
    const problem = assertionProblem(form);
    if (problem) {
      tokenRefusals += 1;
      assertionRefusals[problem] = (assertionRefusals[problem] ?? 0) + 1;
      return json(res, 401, { error: "invalid_client", error_description: `stub: client assertion refused (${problem})` });
    }
    assertionsAccepted += 1;
    issuedToken = `stub-bot-token-${tokenRequests}-${Math.random().toString(36).slice(2)}`;
    entry.outcome = "bot";
    return json(res, 200, { token_type: "Bearer", expires_in: 3600, access_token: issuedToken });
  }
  if (
    registeredCert ||
    tokenPath !== TOKEN_PATH ||
    form.get("grant_type") !== "client_credentials" ||
    form.get("client_id") !== APP_ID ||
    form.get("client_secret") !== APP_PASSWORD ||
    form.get("scope") !== "https://api.botframework.com/.default"
  ) {
    tokenRefusals += 1;
    return json(res, 401, { error: "invalid_client", error_description: "stub: bad client credentials" });
  }
  issuedToken = `${process.env.STUB_TEAMS_TOKEN_MARK ?? "stub-bot-token"}-${tokenRequests}-${Math.random().toString(36).slice(2)}`;
  entry.outcome = "bot";
  return json(res, 200, { token_type: "Bearer", expires_in: 3600, access_token: issuedToken });
}

function signJwt(activity, options = {}) {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: options.alg ?? "RS256", typ: "JWT", kid: options.kid ?? KID };
  const claims = {
    iss: options.iss ?? "https://api.botframework.com",
    aud: options.aud ?? APP_ID,
    exp: options.exp ?? now + 3600,
    nbf: options.nbf ?? now - 60,
    // The Bot Connector's claim name is lower-case `serviceurl`.
    serviceurl: options.serviceUrl ?? activity.serviceUrl,
  };
  const input = `${b64url(header)}.${b64url(claims)}`;
  if (options.none) return `${b64url({ alg: "none", typ: "JWT" })}.${b64url(claims)}.`;
  const signer = createSign("RSA-SHA256");
  signer.update(input);
  const signature = signer.sign(options.rogue ? rogue.privateKey : signing.privateKey).toString("base64url");
  return `${input}.${signature}`;
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", BASE);
  try {
    if (req.method === "GET" && url.pathname === "/v1/.well-known/openidconfiguration") {
      return json(res, 200, { issuer: "https://api.botframework.com", jwks_uri: `${BASE}/v1/.well-known/keys`, id_token_signing_alg_values_supported: ["RS256"] });
    }
    if (req.method === "GET" && url.pathname === "/v1/.well-known/keys") {
      jwksFetches += 1;
      return json(res, 200, { keys: [{ ...publicJwk, kid: KID, use: "sig", endorsements: ["msteams"] }] });
    }
    if (req.method === "POST" && (url.pathname === TOKEN_PATH || OTHER_TENANT_TOKEN_PATH.test(url.pathname))) {
      const form = new URLSearchParams(await readRaw(req));
      tokenRequests += 1;
      if (holdNextTokens > 0) {
        holdNextTokens -= 1;
        heldTokenRequests.push({ res, form, tokenPath: url.pathname });
        return undefined;
      }
      return answerToken(res, form, url.pathname);
    }
    // #785: a stand-in for SharePoint's file download (the smoke names this stub's origin as the files origin).
    const fileMatch = /^\/sharepoint\/([^/]+)$/.exec(url.pathname);
    if (req.method === "GET" && fileMatch) {
      const id = decodeURIComponent(fileMatch[1]);
      const authorization = typeof req.headers.authorization === "string" ? req.headers.authorization : null;
      fileRequests.push({ id, host: req.headers.host ?? "", authorization, at: Date.now() });
      const spec = Object.hasOwn(files, id) ? files[id] : undefined;
      if (!spec) return json(res, 404, { error: "stub: no such file" });
      if (spec.refuseBearer && authorization) return json(res, 401, { error: "stub: this file refuses a bearer" });
      // #837: without tempauth, only a file token issued for this host's own scope is taken (the bot token is not).
      if (![...url.searchParams.keys()].some((key) => key.toLowerCase() === "tempauth")) {
        const scope = `http://${req.headers.host ?? ""}/.default`;
        if (!fileTokens.some((issued) => authorization === `Bearer ${issued.token}` && issued.scope === scope)) return json(res, 401, { error: "stub: no file token for this host" });
      }
      if (spec.location) {
        res.writeHead(spec.status ?? 302, { location: spec.location });
        return res.end();
      }
      const body = spec.bodyBase64 !== undefined ? Buffer.from(spec.bodyBase64, "base64") : Buffer.from(spec.body ?? "", "utf8");
      const headers = { ...(spec.contentType ? { "content-type": spec.contentType } : {}) };
      if (spec.length !== "omit") headers["content-length"] = String(spec.length ?? body.length);
      res.writeHead(spec.status ?? 200, headers);
      return res.end(body);
    }
    // #785 slice b: the Bot API's inline image (bearer required, as the real one), and a storage host it redirects to.
    const botImage = /^\/teams\/v3\/attachments\/([^/]+)\/views\/original$/.exec(url.pathname);
    const storeImage = /^\/imgstore\/([^/]+)$/.exec(url.pathname);
    if (req.method === "GET" && (botImage || storeImage)) {
      const id = decodeURIComponent((botImage ?? storeImage)[1]);
      const authorization = typeof req.headers.authorization === "string" ? req.headers.authorization : null;
      imageRequests.push({ id, path: botImage ? "bot" : "store", host: req.headers.host ?? "", authorization, at: Date.now() });
      if (botImage && (!issuedToken || authorization !== `Bearer ${issuedToken}`)) return json(res, 401, { error: "stub: bad bearer" });
      const spec = Object.hasOwn(images, id) ? images[id] : undefined;
      if (!spec) return json(res, 404, { error: "stub: no such image" });
      if (spec.location) {
        res.writeHead(spec.status ?? 302, { location: spec.location });
        return res.end();
      }
      const body = spec.bodyBase64 !== undefined ? Buffer.from(spec.bodyBase64, "base64") : Buffer.from(spec.body ?? "", "utf8");
      const headers = { ...(spec.contentType ? { "content-type": spec.contentType } : {}) };
      if (spec.length !== "omit") headers["content-length"] = String(spec.length ?? body.length);
      res.writeHead(spec.status ?? 200, headers);
      return res.end(body);
    }
    if (req.method === "POST" && url.pathname === "/_test/images") {
      images = JSON.parse((await readRaw(req)) || "{}").images ?? {};
      return json(res, 200, { ok: true });
    }
    if (req.method === "GET" && url.pathname === "/_test/image-requests") return json(res, 200, { requests: imageRequests });
    if (req.method === "POST" && url.pathname === "/_test/files") {
      files = JSON.parse((await readRaw(req)) || "{}").files ?? {};
      return json(res, 200, { ok: true });
    }
    if (req.method === "GET" && url.pathname === "/_test/file-requests") return json(res, 200, { requests: fileRequests });
    const reply = /^\/teams\/v3\/conversations\/([^/]+)\/activities$/.exec(url.pathname);
    if (req.method === "POST" && reply) {
      const auth = req.headers.authorization ?? "";
      if (!issuedToken || auth !== `Bearer ${issuedToken}`) return json(res, 401, { error: "stub: bad bearer" });
      const body = JSON.parse((await readRaw(req)) || "{}");
      // #784: typing activities are kept apart (and never use up the induced reply failures).
      if (body.type === "typing") {
        const failed = failNextTyping > 0;
        if (failed) failNextTyping -= 1;
        const answer = () => {
          typing.push({ conversationId: decodeURIComponent(reply[1]), at: Date.now(), accepted: !failed, body });
          return failed ? json(res, 503, { error: "stub: induced typing failure" }) : json(res, 201, { id: `typing-${typing.length}` });
        };
        if (holdTypingMs > 0) return void setTimeout(answer, holdTypingMs);
        return answer();
      }
      if (failNextReplies > 0) {
        failNextReplies -= 1;
        return json(res, 503, { error: "stub: induced failure" });
      }
      const id = `reply-${sent.length + 1}`;
      sent.push({ conversationId: decodeURIComponent(reply[1]), at: Date.now(), body, id });
      return json(res, 201, { id });
    }
    // #786: an activity edit (a card's outcome shown to everyone in its chat).
    const edit = /^\/teams\/v3\/conversations\/([^/]+)\/activities\/([^/]+)$/.exec(url.pathname);
    if (req.method === "PUT" && edit) {
      const auth = req.headers.authorization ?? "";
      if (!issuedToken || auth !== `Bearer ${issuedToken}`) return json(res, 401, { error: "stub: bad bearer" });
      const body = JSON.parse((await readRaw(req)) || "{}");
      edits.push({ conversationId: decodeURIComponent(edit[1]), activityId: decodeURIComponent(edit[2]), at: Date.now(), body });
      return json(res, 200, { id: decodeURIComponent(edit[2]) });
    }

    if (req.method === "POST" && url.pathname === "/_test/send") {
      const { target, activity, jwt = {} } = JSON.parse((await readRaw(req)) || "{}");
      const headers = { "Content-Type": "application/json" };
      if (!jwt.omit) headers.Authorization = `Bearer ${signJwt(activity, jwt)}`;
      const response = await fetch(target, { method: "POST", headers, body: JSON.stringify(activity) });
      const raw = await response.text();
      let answer = null;
      try {
        answer = raw ? JSON.parse(raw) : null;
      } catch {
        answer = raw;
      }
      return json(res, 200, { status: response.status, body: answer });
    }
    if (req.method === "POST" && url.pathname === "/_test/fail-tokens") {
      const body = JSON.parse((await readRaw(req)) || "{}");
      failTokenPlan = Array.isArray(body.statuses) ? body.statuses.map((s) => Number(s)) : [];
      return json(res, 200, { ok: true, failTokenPlan });
    }
    if (req.method === "POST" && url.pathname === "/_test/hold-tokens") {
      const body = JSON.parse((await readRaw(req)) || "{}");
      holdNextTokens = Number(body.count) || 0;
      return json(res, 200, { ok: true, holdNextTokens });
    }
    if (req.method === "POST" && url.pathname === "/_test/release") {
      const pending = heldTokenRequests;
      heldTokenRequests = [];
      for (const entry of pending) answerToken(entry.res, entry.form, entry.tokenPath);
      return json(res, 200, { ok: true, released: pending.length });
    }
    if (req.method === "GET" && url.pathname === "/_test/typing") return json(res, 200, { typing });
    if (req.method === "POST" && url.pathname === "/_test/hold-typing") {
      holdTypingMs = Number(JSON.parse((await readRaw(req)) || "{}").ms ?? 0);
      return json(res, 200, { ok: true });
    }
    if (req.method === "POST" && url.pathname === "/_test/fail-typing") {
      failNextTyping = Number(JSON.parse((await readRaw(req)) || "{}").count ?? 0);
      return json(res, 200, { ok: true });
    }
    if (req.method === "POST" && url.pathname === "/_test/fail") {
      const { count } = JSON.parse((await readRaw(req)) || "{}");
      failNextReplies = Number(count) || 0;
      return json(res, 200, { ok: true });
    }
    if (req.method === "GET" && url.pathname === "/_test/sent") return json(res, 200, { sent });
    if (req.method === "GET" && url.pathname === "/_test/edits") return json(res, 200, { edits });
    if (req.method === "POST" && url.pathname === "/_test/cert") {
      const { pem } = JSON.parse((await readRaw(req)) || "{}");
      registeredCert = new X509Certificate(pem);
      return json(res, 200, { ok: true });
    }
    if (req.method === "GET" && url.pathname === "/_test/token-requests") return json(res, 200, { requests: tokenLog });
    if (req.method === "GET" && url.pathname === "/_test/file-tokens") return json(res, 200, { tokens: fileTokens });
    if (req.method === "GET" && url.pathname === "/_test/stats") return json(res, 200, { tokenRequests, tokenRefusals, jwksFetches, heldTokens: heldTokenRequests.length, assertionsAccepted, assertionRefusals });
    // #785 slice b: any other GET is recorded with the image requests, so a row can see a fetch to a path the stub
    // doesn't serve.
    if (req.method === "GET") imageRequests.push({ id: url.pathname, path: "other", host: req.headers.host ?? "", authorization: typeof req.headers.authorization === "string" ? req.headers.authorization : null, at: Date.now() });
    return json(res, 404, { error: "not found" });
  } catch (error) {
    return json(res, 500, { error: String(error) });
  }
});

server.listen(PORT, "127.0.0.1", () => {
  process.stdout.write(`stub teams bot connector on ${BASE}\n`);
});
