#!/usr/bin/env node
// Module checks for signed forwarded identity (#394), against the built modules (npm run build:mindstone first).
// scripts/smoke-signed-identity.sh runs this; each check prints "ok <id>" or "FAIL <id>: <why>", and any FAIL exits 1.
//   V1  every vector in scripts/fixtures/identity-signature-vectors.json: the message rebuilt from its input, the header
//       parsed, and the signature verified at now = ts; the key ids derived from the public keys
//   V2  the window edges that must verify; V3 every negative returns its code; V4 the smokes' signer
//       (scripts/lib/sign-identity.mjs) reproduces every vector's header
//   W1  chat window: now-300 and now+30 accepted, now-301 and now+31 refused; W2 request: now-30 and now+2 accepted,
//       now-31 and now+3 refused
//   R1  restart rule: a request signature at floor(start)+2 refused (identity_signature_before_restart), +3 accepted
//   P1  a chat signature signed with a nonce, and a request signature signed with a model, refused
//   K1  two keys both verify; one key configured refuses the other's; an unknown key id; a third key verifies nothing
//   S1  the scope table: chat on the two turn routes and GET /v1/models; request anywhere else and on GET /v1/models,
//       never on the two turn routes
//   N1  nonce set: a repeat refused, held until ts+32 and gone after, a full set refused (the cap is 200,000)
//   E1  enforcement: off with no key and the flag off (headers trusted, unsigned); on with a key; on with the flag;
//       on with the key setting in any form but an empty list (a string, a misspelled field, an empty object, a number,
//       a list), with no usable key; each of the five headers alone is identity-bearing; a refusal's text doesn't vary;
//       locked out with the flag and no key (every identity-bearing request refused); a missing signature refused, never
//       the install caller; a request with no identity is the install caller
//   MR1 the model rule: equal; a title or summary request exempt; a different model, and a null model on a turn, refused
//   SK2 a stored default session naming a User's conversation is ignored at run time where enforced
//   SK1 the User-session check: a User's Console key, a case variant of it, and a malformed % sequence refused; the
//       Admin's own Console key and the default session not
//   C1  config: a third key, a malformed key and a defaultSessionKey naming a User's conversation (enforcement on) refused
//   U1  the readers (forwardedUserOf, roleHeaderSentOf, requestAudienceOf, usageAttributionOf, decideAdminAccess) given
//       a request whose raw headers differ from its record return the record
//   MK1 a private key is never shown by the admin config view; C2 the doctor's reads (a stored private key by place, a
//       misnamed block); SK3 the Pi adapter's default session goes through the same rule
//   B1  a request signature's body is read once, stashed for the route, and bound (one byte changed is refused); a
//       body over 12 MiB is refused with 413
import { createPrivateKey, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { Readable } from "node:stream";

const root = new URL("..", import.meta.url);
const id = await import(new URL("packages/mindstone-gateway/dist/identity-signature.js", root));
const admin = await import(new URL("packages/mindstone-gateway/dist/admin-api.js", root));
const core = await import(new URL("packages/mindstone-core/dist/index.js", root));
const vectors = JSON.parse(readFileSync(new URL("scripts/fixtures/identity-signature-vectors.json", root), "utf8"));

let failed = 0;
const pass = (name) => console.log(`ok ${name}`);
const fail = (name, why) => {
  failed += 1;
  console.log(`FAIL ${name}: ${why}`);
};
const expect = (name, condition, why) => (condition ? pass(name) : fail(name, why));

const KEYS = vectors.keys;
const config = (...keyIds) => ({ gateway: { consoleIdentity: { publicKeys: keyIds.map((k) => KEYS[k].publicKey) } } });
const keysOf = (...keyIds) => id.consoleIdentityKeys(config(...keyIds));
const byName = Object.fromEntries(vectors.vectors.map((v) => [v.name, v]));
const bodyOf = (b64) => (b64 === null ? null : Buffer.from(b64, "base64"));
const requestOf = (v) => ({
  method: v.input.method ?? (v.input.model === null ? "GET" : "POST"),
  target: v.input.target ?? (v.input.model === null ? "/v1/models" : "/v1/chat/completions"),
});

// --- V1: the vectors
{
  for (const [name, key] of Object.entries(KEYS)) {
    const raw = core.consoleIdentityRawKey(key.publicKey);
    expect(`V1 key ${name} id`, raw && core.consoleIdentityKeyId(raw) === key.kid, `derived ${raw && core.consoleIdentityKeyId(raw)}, vectors say ${key.kid}`);
  }
  const keys = keysOf("A", "B");
  expect("V1 both accepted keys load", keys.size === 2 && keys.has(KEYS.A.kid) && keys.has(KEYS.B.kid), `loaded ${[...keys.keys()]}`);
  for (const v of vectors.vectors) {
    const bodySha256 = v.input.scope === "request" ? id.identityBodyDigest(bodyOf(v.input.bodyBase64)) : null;
    const message = id.identityMessage({ kid: KEYS[v.key].kid, ts: v.input.ts, scope: v.input.scope, nonce: v.input.nonce, method: v.input.method, target: v.input.target, bodySha256, model: v.input.model, headers: v.input.headers });
    expect(`V1 ${v.name} message`, message === v.message && bodySha256 === v.bodySha256, `rebuilt ${message}`);
    const parsed = id.parseIdentitySignature(v.header);
    expect(`V1 ${v.name} header parses`, parsed && parsed.kid === KEYS[v.key].kid && parsed.ts === v.input.ts && parsed.model === v.input.model && parsed.nonce === v.input.nonce, JSON.stringify(parsed));
    const { method, target } = requestOf(v);
    const result = id.verifyIdentitySignature({ header: v.header, method, target, body: bodyOf(v.input.bodyBase64), headers: v.input.headers, now: v.input.ts, keys });
    expect(`V1 ${v.name} verifies`, result.ok, JSON.stringify(result));
  }
}

// --- V2, V3: window edges and negatives
{
  const keys = keysOf("A", "B");
  for (const edge of vectors.acceptedAtWindowEdges) {
    const v = byName[edge.of];
    const { method, target } = requestOf(v);
    const result = id.verifyIdentitySignature({ header: v.header, method, target, body: bodyOf(v.input.bodyBase64), headers: v.input.headers, now: edge.now, keys });
    expect(`V2 ${edge.name}`, result.ok, JSON.stringify(result));
  }
  for (const n of vectors.negatives) {
    const r = n.request;
    const result = id.verifyIdentitySignature({ header: r.header, method: r.method, target: r.target, body: bodyOf(r.bodyBase64), headers: r.headers, now: r.now, keys });
    expect(`V3 ${n.name}`, !result.ok && result.code === n.expect, `got ${JSON.stringify(result)}, want ${n.expect}`);
  }
}

// --- V4: the smokes' signer (scripts/lib/sign-identity.mjs) reproduces every vector's header byte for byte
{
  const lib = await import(new URL("scripts/lib/sign-identity.mjs", root));
  for (const v of vectors.vectors) {
    const header = lib.signIdentity({ privateKey: KEYS[v.key].privateKey, ts: v.input.ts, scope: v.input.scope, nonce: v.input.nonce, method: v.input.method, target: v.input.target, body: bodyOf(v.input.bodyBase64), model: v.input.model, headers: Object.fromEntries(Object.entries(v.input.headers).filter(([, value]) => value !== null)) });
    expect(`V4 ${v.name} signer`, header === v.header, header);
  }
  const fresh = lib.generateIdentityKeys();
  expect("V4 a fresh key pair loads", id.consoleIdentityKeys({ gateway: { consoleIdentity: { publicKeys: [fresh.publicKey] } } }).has(fresh.kid), fresh.kid);
}

// Signing here, with the vectors' key A, for the checks below.
const signer = (keyId = "A") => {
  const key = createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(KEYS[keyId].privateKey.slice("ed25519-priv:".length), "base64")]), format: "der", type: "pkcs8" });
  return ({ ts, scope, nonce = null, method = null, target = null, body = null, model = null, headers }) => {
    const kid = KEYS[keyId].kid;
    const full = Object.fromEntries(id.FORWARDED_IDENTITY_HEADERS.map((h) => [h, headers[h] ?? null]));
    const message = id.identityMessage({ kid, ts, scope, nonce, method: scope === "request" ? method : null, target: scope === "request" ? target : null, bodySha256: scope === "request" ? id.identityBodyDigest(body) : null, model: scope === "chat" ? model : null, headers: full });
    const sig = sign(null, Buffer.from(message, "utf8"), key).toString("base64url");
    return `v1;kid=${kid};ts=${ts};scope=${scope};nonce=${nonce ?? ""};model=${model === null ? "" : encodeURIComponent(model)};sig=${sig}`;
  };
};
const signA = signer("A");
const USER = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b8ca", "x-mindstone-user-role": "USER" };
const fullHeaders = (headers) => Object.fromEntries(id.FORWARDED_IDENTITY_HEADERS.map((h) => [h, headers[h] ?? null]));
let nonceCounter = 0;
const freshNonce = () => Buffer.from(`nonce-${String(nonceCounter++).padStart(10, "0")}`).toString("base64url").slice(0, 22);

// --- W1, W2: the windows, explicitly
{
  const keys = keysOf("A");
  const now = 1_800_000_000;
  const chatAt = (ts) => id.verifyIdentitySignature({ header: signA({ ts, scope: "chat", model: "mindstone/default", headers: USER }), method: "POST", target: "/v1/chat/completions", body: null, headers: fullHeaders(USER), now, keys });
  expect("W1 chat now-300 accepted", chatAt(now - 300).ok, "refused");
  expect("W1 chat now-301 refused", chatAt(now - 301).code === "identity_signature_expired", JSON.stringify(chatAt(now - 301)));
  expect("W1 chat now+30 accepted", chatAt(now + 30).ok, "refused");
  expect("W1 chat now+31 refused", chatAt(now + 31).code === "identity_signature_expired", JSON.stringify(chatAt(now + 31)));
  const requestAt = (ts) => id.verifyIdentitySignature({ header: signA({ ts, scope: "request", nonce: "AAECAwQFBgcICQoLDA0ODw", method: "GET", target: "/admin/status", headers: USER }), method: "GET", target: "/admin/status", body: null, headers: fullHeaders(USER), now, keys });
  expect("W2 request now-30 accepted", requestAt(now - 30).ok, "refused");
  expect("W2 request now-31 refused", requestAt(now - 31).code === "identity_signature_expired", JSON.stringify(requestAt(now - 31)));
  expect("W2 request now+2 accepted", requestAt(now + 2).ok, "refused");
  expect("W2 request now+3 refused", requestAt(now + 3).code === "identity_signature_expired", JSON.stringify(requestAt(now + 3)));
}

/** A request object the check can read: headers, method, url, and a body stream. */
function fakeRequest({ method = "GET", url = "/", headers = {}, body = null }) {
  const req = Readable.from(body && body.length ? [body] : []);
  req.method = method;
  req.url = url;
  req.headers = Object.fromEntries(Object.entries(headers).filter(([, v]) => v !== null && v !== undefined).map(([k, v]) => [k.toLowerCase(), v]));
  return req;
}
const START = 1_800_000_000;
const checkAt = (now, options = {}) => new id.ForwardedIdentityCheck({ now: () => now, processStartSeconds: START, log: () => undefined, ...options });
const signedRequest = ({ ts, method = "GET", url = "/admin/status", headers = USER, body = null, nonce = freshNonce(), sign = signA }) =>
  fakeRequest({ method, url, body, headers: { ...headers, [id.IDENTITY_SIGNATURE_HEADER]: sign({ ts, scope: "request", nonce, method, target: url, body, headers }) } });
const signedChat = ({ ts, method = "POST", url = "/v1/chat/completions", headers = USER, model = "mindstone/default", sign = signA }) =>
  fakeRequest({ method, url, headers: { ...headers, [id.IDENTITY_SIGNATURE_HEADER]: sign({ ts, scope: "chat", model, headers }) } });

// --- R1: the restart rule
{
  const now = START + 10;
  const at = (ts) => checkAt(now).check(signedRequest({ ts }), config("A"));
  const edge = await at(START + 2);
  expect("R1 restart edge floor(start)+2 refused", edge?.code === "identity_signature_before_restart", JSON.stringify(edge));
  const after = await at(START + 3);
  expect("R1 floor(start)+3 accepted", after === undefined, JSON.stringify(after));
  const chat = await checkAt(now).check(signedChat({ ts: START }), config("A"));
  expect("R1 chat scope has no restart rule", chat === undefined, JSON.stringify(chat));
}

// --- P1: header strictness the signature alone can't show (each request is validly signed over what it sends)
{
  const now = START + 100;
  const rawSign = ({ ts, scope, nonce, method, target, model, headers }) => {
    const pkcs8 = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(KEYS.A.privateKey.slice("ed25519-priv:".length), "base64")]);
    const message = id.identityMessage({ kid: KEYS.A.kid, ts, scope, nonce, method, target, bodySha256: null, model, headers: fullHeaders(headers) });
    const sig = sign(null, Buffer.from(message, "utf8"), createPrivateKey({ key: pkcs8, format: "der", type: "pkcs8" })).toString("base64url");
    return `v1;kid=${KEYS.A.kid};ts=${ts};scope=${scope};nonce=${nonce ?? ""};model=${model === null ? "" : encodeURIComponent(model)};sig=${sig}`;
  };
  const chatWithNonce = fakeRequest({ method: "POST", url: "/v1/chat/completions", headers: { ...USER, [id.IDENTITY_SIGNATURE_HEADER]: rawSign({ ts: now, scope: "chat", nonce: "AAECAwQFBgcICQoLDA0ODw", method: null, target: null, model: "mindstone/default", headers: USER }) } });
  const chatWithNonceResult = await checkAt(now).check(chatWithNonce, config("A"));
  expect("P1 a chat signature signed with a nonce refused", chatWithNonceResult?.code === "identity_signature_invalid", JSON.stringify(chatWithNonceResult));
  const requestWithModel = fakeRequest({ method: "GET", url: "/admin/status", headers: { ...USER, [id.IDENTITY_SIGNATURE_HEADER]: rawSign({ ts: now, scope: "request", nonce: freshNonce(), method: "GET", target: "/admin/status", model: "mindstone/default", headers: USER }) } });
  const requestWithModelResult = await checkAt(now).check(requestWithModel, config("A"));
  expect("P1 a request signature signed with a model refused", requestWithModelResult?.code === "identity_signature_invalid", JSON.stringify(requestWithModelResult));
}

// --- K1: keys
{
  const now = START + 100;
  const signB = signer("B");
  // A configured key's signature made over another key id (in the message and the header): the id picks the key.
  const lib = await import(new URL("scripts/lib/sign-identity.mjs", root));
  const otherKid = fakeRequest({ method: "POST", url: "/v1/chat/completions", headers: { ...USER, [id.IDENTITY_SIGNATURE_HEADER]: lib.signIdentity({ privateKey: KEYS.A.privateKey, kid: KEYS.unknown.kid, ts: now, scope: "chat", model: "mindstone/default", headers: USER }) } });
  const otherKidResult = await checkAt(now).check(otherKid, config("A"));
  expect("K1 a configured key's signature under an unknown key id refused", otherKidResult?.code === "identity_signature_invalid", JSON.stringify(otherKidResult));
  const withB = await checkAt(now).check(signedChat({ ts: now, sign: signB }), config("A", "B"));
  expect("K1 the second key verifies", withB === undefined, JSON.stringify(withB));
  const onlyA = await checkAt(now).check(signedChat({ ts: now, sign: signB }), config("A"));
  expect("K1 a key not configured is refused", onlyA?.code === "identity_signature_invalid", JSON.stringify(onlyA));
  const unknown = await checkAt(now).check(signedChat({ ts: now, sign: signer("unknown") }), config("A", "B"));
  expect("K1 unknown kid refused", unknown?.code === "identity_signature_invalid", JSON.stringify(unknown));
  const three = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey, KEYS.B.publicKey, KEYS.unknown.publicKey] } } };
  expect("K1 a third key verifies nothing", id.consoleIdentityKeys(three).size === 0, `loaded ${id.consoleIdentityKeys(three).size}`);
  const threeResult = await checkAt(now).check(signedChat({ ts: now }), three);
  expect("K1 a third key refuses a good signature", threeResult?.code === "identity_signature_invalid", JSON.stringify(threeResult));
  const malformed = { gateway: { consoleIdentity: { publicKeys: ["ed25519:not-a-key"] } } };
  const malformedResult = await checkAt(now).check(signedChat({ ts: now }), malformed);
  expect("K1 a malformed key enforces and verifies nothing", malformedResult?.code === "identity_signature_invalid", JSON.stringify(malformedResult));
}

// --- S1: the scope table
{
  const now = START + 100;
  const cases = [
    ["chat on POST /v1/chat/completions", signedChat({ ts: now }), undefined],
    ["chat on POST /v1/responses", signedChat({ ts: now, url: "/v1/responses" }), undefined],
    ["chat on GET /v1/models", signedChat({ ts: now, method: "GET", url: "/v1/models", model: null }), undefined],
    ["chat on GET /admin/status", signedChat({ ts: now, method: "GET", url: "/admin/status", model: null }), "identity_signature_scope"],
    ["chat on POST /chat/send", signedChat({ ts: now, url: "/chat/send" }), "identity_signature_scope"],
    ["request on GET /admin/status", signedRequest({ ts: now }), undefined],
    ["request on GET /v1/models", signedRequest({ ts: now, url: "/v1/models" }), undefined],
    ["request on POST /v1/chat/completions", signedRequest({ ts: now, method: "POST", url: "/v1/chat/completions", body: Buffer.from("{}") }), "identity_signature_scope"],
    ["request on POST /v1/responses", signedRequest({ ts: now, method: "POST", url: "/v1/responses", body: Buffer.from("{}") }), "identity_signature_scope"],
  ];
  for (const [name, req, code] of cases) {
    const result = await checkAt(now).check(req, config("A"));
    expect(`S1 ${name}`, code === undefined ? result === undefined : result?.code === code && result.status === 403, JSON.stringify(result));
  }
}

// --- N1: the nonce set
{
  const now = START + 100;
  const check = checkAt(now);
  const nonce = freshNonce();
  const first = await check.check(signedRequest({ ts: now, nonce }), config("A"));
  const second = await check.check(signedRequest({ ts: now, nonce }), config("A"));
  expect("N1 nonce set: the first use accepted", first === undefined, JSON.stringify(first));
  expect("N1 nonce set: a repeat refused", second?.code === "identity_signature_replayed" && second.status === 401, JSON.stringify(second));
  const other = await check.check(signedRequest({ ts: now }), config("A"));
  expect("N1 another nonce accepted", other === undefined, JSON.stringify(other));
  const set = new id.IdentityReplaySet(3);
  const ts = 1000;
  expect("N1 set: first use", set.use("k", "n1", ts, ts) === "ok", "not ok");
  expect("N1 set: repeat at ts+32 still refused", set.use("k", "n1", ts, ts + 32) === "replayed", "not replayed");
  set.sweep(ts + 32);
  expect("N1 set: held until ts+32", set.size === 1, `size ${set.size}`);
  set.sweep(ts + 33);
  expect("N1 set: expiry at ts+32 (gone at ts+33)", set.size === 0, `size ${set.size}`);
  const full = new id.IdentityReplaySet(3);
  for (const n of ["a", "b", "c"]) full.use("k", n, ts, ts);
  expect("N1 full set refused", full.use("k", "d", ts, ts) === "full" && full.size === 3, `size ${full.size}`);
  expect("N1 full set evicts nothing (a held nonce stays refused)", full.use("k", "a", ts, ts) === "replayed", "a held nonce was evicted");
  full.sweep(ts + 33);
  expect("N1 full set frees on expiry", full.use("k", "d", ts + 33, ts + 33) === "ok", "still full");
  expect("N1 the cap is 200,000", id.REPLAY_SET_MAX === 200_000 && new id.IdentityReplaySet().max === 200_000, `cap ${id.REPLAY_SET_MAX}`);
  const fullCheck = checkAt(now, { replay: new id.IdentityReplaySet(1) });
  await fullCheck.check(signedRequest({ ts: now }), config("A"));
  const refused = await fullCheck.check(signedRequest({ ts: now }), config("A"));
  expect("N1 a full set answers 503", refused?.code === "identity_replay_cache_full" && refused.status === 503, JSON.stringify(refused));
}

// --- E1: enforcement
{
  const now = START + 100;
  const unsignedClaim = () => fakeRequest({ method: "POST", url: "/v1/chat/completions", headers: { "x-mindstone-user-id": "u1", "x-mindstone-user-role": "admin" } });
  const off = unsignedClaim();
  const offResult = await checkAt(now).check(off, {});
  expect("E1 no key, flag off: unsigned headers trusted", offResult === undefined && id.forwardedIdentityOf(off).state === "unsigned" && id.forwardedUserOf(off).userRole === "admin", JSON.stringify(id.forwardedIdentityOf(off)));
  expect("E1 enforcement off without a key and the flag", !core.consoleIdentityEnforced({}) && !core.consoleIdentityEnforced({ multiUser: { enabled: "yes" } }), "on");
  const keyOn = await checkAt(now).check(unsignedClaim(), config("A"));
  expect("E1 key, flag off: a missing signature refused", keyOn?.code === "identity_signature_required" && keyOn.status === 401, JSON.stringify(keyOn));
  const flagOnly = { multiUser: { enabled: true } };
  expect("E1 the flag alone enforces", core.consoleIdentityEnforced(flagOnly) && core.consoleIdentityLockedOut(flagOnly), "not enforced");
  const lockedUnsigned = await checkAt(now).check(unsignedClaim(), flagOnly);
  expect("E1 flag on, no key: an unsigned claim refused", lockedUnsigned?.code === "identity_signature_required", JSON.stringify(lockedUnsigned));
  const lockedSigned = await checkAt(now).check(signedChat({ ts: now }), flagOnly);
  expect("E1 flag on, no key: a signed claim refused (nothing verifies)", lockedSigned?.code === "identity_signature_invalid", JSON.stringify(lockedSigned));
  const blank = fakeRequest({ method: "GET", url: "/v1/models", headers: { "x-mindstone-user-role": "" } });
  const blankResult = await checkAt(now).check(blank, config("A"));
  expect("E1 a blank role header alone is identity-bearing", blankResult?.code === "identity_signature_required", JSON.stringify(blankResult));
  const bare = fakeRequest({ method: "POST", url: "/v1/chat/completions" });
  const bareResult = await checkAt(now).check(bare, flagOnly);
  expect("E1 no identity: the install caller, even locked out", bareResult === undefined && id.forwardedIdentityOf(bare).state === "none" && id.requestAudienceOf(bare) === "owner", JSON.stringify(id.forwardedIdentityOf(bare)));
  const sigOnly = fakeRequest({ method: "GET", url: "/admin/status", headers: { [id.IDENTITY_SIGNATURE_HEADER]: "v1;garbage" } });
  const sigOnlyResult = await checkAt(now).check(sigOnly, config("A"));
  expect("E1 a signature header alone is checked", sigOnlyResult?.code === "identity_signature_invalid", JSON.stringify(sigOnlyResult));
  // The key setting in any form but an empty list turns enforcement on; one that can't be read as keys verifies nothing.
  for (const [label, block] of [["a null block", null], ["a string publicKeys", { publicKeys: KEYS.A.publicKey }], ["a misspelled publicKey", { publicKey: [KEYS.A.publicKey] }], ["an empty object", {}], ["a number", 5], ["a list in place of the object", [KEYS.A.publicKey]]]) {
    const cfg = { gateway: { consoleIdentity: block } };
    const unsigned = await checkAt(now).check(unsignedClaim(), cfg);
    const signedResult = await checkAt(now).check(signedChat({ ts: now }), cfg);
    expect(`E1 ${label}: enforced with no usable key`, core.consoleIdentityEnforced(cfg) && core.consoleIdentityUsableKeyCount(cfg) === 0 && core.consoleIdentityLockedOut(cfg), "not enforced");
    expect(`E1 ${label}: an unsigned claim refused`, unsigned?.code === "identity_signature_required", JSON.stringify(unsigned));
    expect(`E1 ${label}: a signed claim refused`, signedResult?.code === "identity_signature_invalid", JSON.stringify(signedResult));
  }
  const emptyList = { gateway: { consoleIdentity: { publicKeys: [] } } };
  expect("E1 an empty key list leaves enforcement off", !core.consoleIdentityEnforced(emptyList) && (await checkAt(now).check(unsignedClaim(), emptyList)) === undefined, "on");
  // An empty key list turns enforcement off only with Users' agents off: with them on it is enforced, and nothing verifies.
  const emptyListFlagOn = { gateway: { consoleIdentity: { publicKeys: [] } }, multiUser: { enabled: true } };
  const emptyOnUnsigned = await checkAt(now).check(unsignedClaim(), emptyListFlagOn);
  const emptyOnSigned = await checkAt(now).check(signedChat({ ts: now }), emptyListFlagOn);
  expect("E1 an empty key list with multiUser on: enforced, locked out", core.consoleIdentityEnforced(emptyListFlagOn) && core.consoleIdentityLockedOut(emptyListFlagOn), "not enforced");
  expect("E1 an empty key list with multiUser on: an unsigned claim refused", emptyOnUnsigned?.code === "identity_signature_required", JSON.stringify(emptyOnUnsigned));
  expect("E1 an empty key list with multiUser on: a signed claim refused", emptyOnSigned?.code === "identity_signature_invalid", JSON.stringify(emptyOnSigned));
  // Any of the five headers makes a request identity-bearing.
  for (const header of ["x-mindstone-conversation-id", "x-mindstone-history", "x-mindstone-parent-message-id"]) {
    const alone = await checkAt(now).check(fakeRequest({ method: "POST", url: "/v1/chat/completions", headers: { [header]: "x" } }), config("A"));
    expect(`E1 ${header === "x-mindstone-conversation-id" ? "a conversation id" : header === "x-mindstone-history" ? "a history header" : "a parent id"} alone is identity-bearing`, alone?.code === "identity_signature_required", JSON.stringify(alone));
  }
  // A refusal says the same whatever the install's state.
  const lockedText = (await checkAt(now).check(unsignedClaim(), flagOnly))?.error;
  const keyedText = (await checkAt(now).check(unsignedClaim(), config("A")))?.error;
  expect("E1 a locked-out refusal says the same as any other", lockedText !== undefined && lockedText === keyedText, `${lockedText} / ${keyedText}`);
  const good = signedChat({ ts: now });
  await checkAt(now).check(good, config("A"));
  const recorded = id.forwardedIdentityOf(good);
  expect("E1 a valid signature records the signed identity", recorded.state === "signed" && recorded.scope === "chat" && recorded.kid === KEYS.A.kid && recorded.model === "mindstone/default", JSON.stringify(recorded));
  expect("E1 status of a verified request", JSON.stringify(id.identityStatusOf(good)) === JSON.stringify({ signed: true, verified: true, kid: KEYS.A.kid }), JSON.stringify(id.identityStatusOf(good)));
  expect("E1 status of an unsigned request", JSON.stringify(id.identityStatusOf(off)) === JSON.stringify({ signed: false, verified: false, kid: null }), JSON.stringify(id.identityStatusOf(off)));
}

// --- MR1: the model rule
{
  const signed = (model) => ({ state: "signed", scope: "chat", kid: KEYS.A.kid, model, headers: fullHeaders(USER) });
  expect("MR1 model rule: equal accepted", id.signedModelAllowed(signed("mindstone/default"), "mindstone/default", false), "refused");
  expect("MR1 model rule: a different model refused", !id.signedModelAllowed(signed("mindstone/default"), "mindstone/research", false), "accepted");
  expect("MR1 model rule: a null model on a turn refused", !id.signedModelAllowed(signed(null), "mindstone/default", false) && !id.signedModelAllowed(signed(null), undefined, false), "accepted");
  expect("MR1 model rule: a title or summary request exempt", id.signedModelAllowed(signed("mindstone/default"), "mindstone/title", true) && id.signedModelAllowed(signed(null), "mindstone/summary", true), "refused");
  expect("MR1 model rule: unsigned requests untouched", id.signedModelAllowed({ state: "unsigned", headers: fullHeaders(USER), signatureSent: false }, "x", false), "refused");
}

// --- SK1: the User-session check
{
  const userKey = "agent:console:console:non-owner%3A6650f1c2a9b3e4d5f6a7b8ca:c0ffee00-0000-4000-8000-000000000001";
  expect("SK1 a User's Console key refused", core.namesUserConsoleSession(userKey), "not refused");
  expect("SK1 a hashed long User key refused", core.namesUserConsoleSession("agent:console:console:non-owner%3Ah-0123456789abcdef0123456789abcdef:conv"), "not refused");
  // A case variant: another key whose stored file name differs from the User's only in letter case.
  const name = Buffer.from(userKey, "utf8").toString("base64url");
  let variant;
  for (let i = 0; i < 45 && !variant; i += 1) {
    const c = name[i];
    const flipped = c === c.toLowerCase() ? c.toUpperCase() : c.toLowerCase();
    if (flipped === c) continue;
    const bytes = Buffer.from(name.slice(0, i) + flipped + name.slice(i + 1), "base64url");
    const text = bytes.toString("utf8");
    if (Buffer.from(text, "utf8").equals(bytes) && text !== userKey) variant = text;
  }
  expect("SK1 a case variant of a User's key exists for the test", variant !== undefined && !variant.startsWith("agent:console:console:non-owner"), `variant ${JSON.stringify(variant)}`);
  expect("SK1 a case variant of a User's key refused", variant !== undefined && core.namesUserConsoleSession(variant), `not refused: ${JSON.stringify(variant)}`);
  expect("SK1 a malformed % sequence refused", core.namesUserConsoleSession("agent:default:100%zz"), "not refused");
  expect("SK1 the Admin's own Console key not refused", !core.namesUserConsoleSession("agent:console:console:6650f1c2a9b3e4d5f6a7b8c9:c0ffee00-0000-4000-8000-000000000001"), "refused");
  // A stored default naming a User's conversation is ignored where identity is enforced (the connector DM and bare-token path).
  {
    const stored = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey] } }, session: { mode: "single", defaultSessionKey: userKey } };
    const dm = core.resolveConfiguredSessionKey(stored, { agentId: "default", channel: "teams", chatType: "direct", senderId: "owner-aad-id" });
    expect("SK2 a stored default naming a User's conversation is ignored at run time", core.resolveDefaultSessionKey(stored) === "agent:default:main" && dm === "agent:default:main", `${core.resolveDefaultSessionKey(stored)} / ${dm}`);
    const off = { session: { mode: "single", defaultSessionKey: userKey } };
    expect("SK2 control: without enforcement the stored default is used as before", core.resolveDefaultSessionKey(off) === userKey, core.resolveDefaultSessionKey(off));
  }
  expect("SK1 the default session not refused", !core.namesUserConsoleSession("agent:default:main") && !core.namesUserConsoleSession(undefined), "refused");
}

// --- C1: config validation
{
  const base = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey] } } };
  expect("C1 one key validates", core.consoleIdentityConfigIssues(base).length === 0, core.consoleIdentityConfigIssues(base).join("; "));
  const three = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey, KEYS.B.publicKey, KEYS.unknown.publicKey] } } };
  expect("C1 a third key refused", core.consoleIdentityConfigIssues(three).some((i) => /at most 2/.test(i)), core.consoleIdentityConfigIssues(three).join("; "));
  const bad = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.privateKey] } } };
  expect("C1 a malformed key refused", core.consoleIdentityConfigIssues(bad).length === 1, core.consoleIdentityConfigIssues(bad).join("; "));
  expect("C1 an unchanged stored key not re-checked", core.consoleIdentityConfigIssues(bad, bad).length === 0, "re-checked");
  expect("C1 config validation reports a malformed key", core.validateMindStoneConfig(bad, { before: {} }).some((i) => /consoleIdentity/.test(i)), core.validateMindStoneConfig(bad, { before: {} }).join("; "));
  const userKey = "agent:console:console:non-owner%3A6650f1c2a9b3e4d5f6a7b8ca:conv";
  const enforcedDefault = { ...base, session: { mode: "single", defaultSessionKey: userKey } };
  expect("C1 a default session naming a User's conversation refused", core.validateMindStoneConfig(enforcedDefault, { before: base }).some((i) => /defaultSessionKey/.test(i)), core.validateMindStoneConfig(enforcedDefault, { before: base }).join("; "));
  expect("C1 the same default without enforcement not refused", !core.validateMindStoneConfig({ session: { mode: "single", defaultSessionKey: userKey } }, { before: {} }).some((i) => /defaultSessionKey/.test(i)), "refused");
}

// --- U1: the readers read the record, never the raw headers
{
  const req = fakeRequest({ method: "GET", url: "/admin/usage", headers: { "x-mindstone-user-id": "raw-user", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "raw-conv", "x-mindstone-admin-token": "an-admin-credential-0123" } });
  id.recordForwardedIdentity(req, { state: "signed", scope: "request", kid: KEYS.A.kid, model: null, headers: fullHeaders({ "x-mindstone-user-id": "signed-user", "x-mindstone-user-role": "USER", "x-mindstone-conversation-id": "signed-conv" }) });
  const user = id.forwardedUserOf(req);
  expect("U1 forwardedUserOf reads the record", user.userId === "signed-user" && user.userRole === "USER" && user.conversationId === "signed-conv", JSON.stringify(user));
  expect("U1 requestAudienceOf reads the record", id.requestAudienceOf(req) === "non_owner", id.requestAudienceOf(req));
  const attribution = id.usageAttributionOf(req);
  expect("U1 usageAttributionOf reads the record", attribution.userId === "signed-user" && attribution.conversationId === "signed-conv", JSON.stringify(attribution));
  const none = fakeRequest({ headers: { "x-mindstone-user-role": "admin", "x-mindstone-user-id": "raw-user" } });
  id.recordForwardedIdentity(none, { state: "none" });
  expect("U1 roleHeaderSentOf reads the record", id.roleHeaderSentOf(none) === false && id.forwardedUserOf(none).userId === undefined && id.requestAudienceOf(none) === "owner", `${id.roleHeaderSentOf(none)} ${JSON.stringify(id.forwardedUserOf(none))}`);
  const blankRecorded = fakeRequest({ headers: {} });
  id.recordForwardedIdentity(blankRecorded, { state: "signed", scope: "chat", kid: KEYS.A.kid, model: null, headers: fullHeaders({ "x-mindstone-user-id": "u", "x-mindstone-user-role": "" }) });
  expect("U1 roleHeaderSentOf: a recorded blank role is sent", id.roleHeaderSentOf(blankRecorded) === true && id.requestAudienceOf(blankRecorded) === "non_owner", "not sent");
  process.env.SIGNED_IDENTITY_CHECKS_TOKEN = "service-token-for-the-module-checks";
  process.env.SIGNED_IDENTITY_CHECKS_ADMIN = "an-admin-credential-0123";
  const gateConfig = { gateway: { auth: { mode: "token", tokenEnv: "SIGNED_IDENTITY_CHECKS_TOKEN" }, admin: { tokenEnv: "SIGNED_IDENTITY_CHECKS_ADMIN" } } };
  const asUser = admin.decideAdminAccess({ config: gateConfig, configPath: "/nonexistent/config.json", headers: req.headers, userRole: id.forwardedUserOf(req).userRole });
  expect("U1 decideAdminAccess reads the recorded role", asUser.allowed === false && asUser.status === 403, JSON.stringify(asUser));
  const asAdmin = admin.decideAdminAccess({ config: gateConfig, configPath: "/nonexistent/config.json", headers: { "x-mindstone-admin-token": "an-admin-credential-0123" }, userRole: "admin" });
  expect("U1 decideAdminAccess control: a recorded admin passes", asAdmin.allowed === true && asAdmin.admin === true, JSON.stringify(asAdmin));
}

// --- B1: a request signature's body
{
  const now = START + 100;
  const body = Buffer.from(JSON.stringify({ default: { description: "x" } }));
  const req = signedRequest({ ts: now, method: "PATCH", url: "/admin/config/agents", body, headers: { "x-mindstone-user-id": "admin-1", "x-mindstone-user-role": "admin" } });
  const result = await checkAt(now).check(req, config("A"));
  expect("B1 a signed body verifies", result === undefined, JSON.stringify(result));
  expect("B1 the body is stashed for the route", id.stashedRequestBody(req)?.equals(body), "not stashed");
  const nonce = freshNonce();
  const headers = { "x-mindstone-user-id": "admin-1", "x-mindstone-user-role": "admin" };
  const header = signA({ ts: now, scope: "request", nonce, method: "PATCH", target: "/admin/config/agents", body, headers });
  const changed = Buffer.from(body);
  changed[changed.length - 2] ^= 1;
  const tampered = await checkAt(now).check(fakeRequest({ method: "PATCH", url: "/admin/config/agents", body: changed, headers: { ...headers, [id.IDENTITY_SIGNATURE_HEADER]: header } }), config("A"));
  expect("B1 one body byte changed refused", tampered?.code === "identity_signature_invalid", JSON.stringify(tampered));
  const bodyless = await checkAt(now).check(fakeRequest({ method: "PATCH", url: "/admin/config/agents", body: Buffer.from("{}"), headers: { ...headers, [id.IDENTITY_SIGNATURE_HEADER]: signA({ ts: now, scope: "request", nonce: freshNonce(), method: "PATCH", target: "/admin/config/agents", body: null, headers }) } }), config("A"));
  expect("B1 a signature with no body refuses a request with one", bodyless?.code === "identity_signature_invalid", JSON.stringify(bodyless));
  const huge = Buffer.alloc(id.SIGNED_REQUEST_BODY_MAX_BYTES + 1, 0x20);
  const tooLarge = await checkAt(now).check(signedRequest({ ts: now, method: "POST", url: "/admin/knowledgebases/x/sources", body: huge, headers }), config("A"));
  // A sender past the limit can't hold the connection open: it closes within 2 s of the refusal.
  {
    let sent = 0;
    const endless = new Readable({ read() { if (sent < id.SIGNED_REQUEST_BODY_MAX_BYTES + 1024 * 1024) { sent += 1024 * 1024; this.push(Buffer.alloc(1024 * 1024, 0x20)); } } });
    endless.method = "POST";
    endless.url = "/admin/knowledgebases/x/sources";
    const nonce = freshNonce();
    endless.headers = { ...headers, [id.IDENTITY_SIGNATURE_HEADER]: signA({ ts: now, scope: "request", nonce, method: "POST", target: "/admin/knowledgebases/x/sources", body: Buffer.from("x"), headers }) };
    // Raced with a timeout: a check that waits for the end of an endless body never answers.
    const refused = await Promise.race([checkAt(now).check(endless, config("A")), new Promise((resolve) => setTimeout(() => resolve("no answer in 5 s"), 5000))]);
    if (refused === "no answer in 5 s") endless.destroy();
    else await new Promise((resolve) => setTimeout(resolve, 2300));
    expect("B1 a sender past 12 MiB is refused and its connection closes within 2 s", refused?.status === 413 && endless.destroyed === true, `${JSON.stringify(refused)} destroyed=${endless.destroyed}`);
  }
  expect("B1 a body over 12 MiB: 413", tooLarge?.status === 413 && tooLarge.code === "request_too_large" && id.SIGNED_REQUEST_BODY_MAX_BYTES === 12 * 1024 * 1024, JSON.stringify(tooLarge));
}

// --- MK1: a private key is never shown by the admin config view, whatever its setting's name
{
  const view = admin.maskConfig({ gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey, KEYS.B.privateKey] } }, tools: { notes: `pasted ${KEYS.B.privateKey}` }, other: { privateKey: KEYS.A.privateKey, description: KEYS.A.privateKey } });
  const text = JSON.stringify(view);
  expect("MK1 a private key in publicKeys is masked, the public key beside it shown", !text.includes(KEYS.B.privateKey) && !text.includes("ed25519-priv:") && view.gateway.consoleIdentity.publicKeys[0] === KEYS.A.publicKey, text);
  expect("MK1 a private key under any other name is masked", view.other.privateKey?.set === true && view.other.description?.set === true && view.tools.notes?.set === true, text);
}

// --- C2: what the doctor reads about the key setting
{
  const stored = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey, KEYS.B.privateKey] } } };
  const issues = core.consoleIdentityConfigIssues(stored);
  expect("C2 a stored private key is a problem, named by place, never by value", issues.length === 1 && /publicKeys\[1\]/.test(issues[0]) && !issues[0].includes(KEYS.B.privateKey.slice(13)), issues.join("; "));
  const misnamed = core.consoleIdentityMisnamedBlocks({ gateway: { consoleidentity: {}, consoleIdentiy: {}, consoleIdentity: { publicKeys: [] }, auth: {} }, consoleIdentity: {}, memory: {} });
  expect("C2 a misnamed block is found (starts with console or contains identity, any case)", JSON.stringify(misnamed) === JSON.stringify(["gateway.consoleidentity", "gateway.consoleIdentiy", "consoleIdentity"]), JSON.stringify(misnamed));
  const privateBlock = { gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey], privateKey: KEYS.B.privateKey, nested: { keys: [`note ${KEYS.B.privateKey.toUpperCase()}`] }, [KEYS.B.privateKey]: true } } };
  const places = core.consoleIdentityPrivateKeyPlaces(privateBlock);
  expect("C2 a private key anywhere in the block is found by place, never by value", JSON.stringify(places) === JSON.stringify(["gateway.consoleIdentity.privateKey", "gateway.consoleIdentity.nested.keys[0]", "gateway.consoleIdentity (a key name)"]) && !JSON.stringify(places).includes(KEYS.B.privateKey.slice(13, 30)), JSON.stringify(places));
  expect("C2 control: public keys alone hold no private key", core.consoleIdentityPrivateKeyPlaces({ gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey] } } }).length === 0, "found one");
}

// --- SK3: the Pi adapter's default session goes through the same rule (its transcript status tool)
{
  const { mkdtempSync, mkdirSync, writeFileSync, rmSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const runtime = mkdtempSync(join(tmpdir(), "signed-identity-pi-"));
  mkdirSync(join(runtime, "mindstone"), { recursive: true });
  const userKey = "agent:console:console:non-owner%3A6650f1c2a9b3e4d5f6a7b8ca:c0ffee00-0000-4000-8000-000000000001";
  const saved = { runtime: process.env.MINDSTONE_AGENT_RUNTIME_DIR, data: process.env.MINDSTONE_AGENT_DATA_DIR, config: process.env.MINDSTONE_AGENT_CONFIG };
  process.env.MINDSTONE_AGENT_RUNTIME_DIR = runtime;
  delete process.env.MINDSTONE_AGENT_DATA_DIR;
  delete process.env.MINDSTONE_AGENT_CONFIG;
  const tools = {};
  const pi = new Proxy({}, { get: (_target, name) => (name === "registerTool" ? (tool) => { tools[tool.name] = tool; } : () => undefined) });
  (await import(new URL("packages/mindstone-pi-adapter/dist/index.js", root))).default(pi);
  const sessionShown = async (config) => {
    writeFileSync(join(runtime, "mindstone", "config.json"), JSON.stringify(config));
    const result = await tools.mindstone_transcript_status.execute("t", {});
    return /Session: (\S+)/.exec(result.content?.[0]?.text ?? "")?.[1];
  };
  const enforced = await sessionShown({ gateway: { consoleIdentity: { publicKeys: [KEYS.A.publicKey] } }, session: { mode: "single", defaultSessionKey: userKey } });
  const control = await sessionShown({ session: { mode: "single", defaultSessionKey: userKey } });
  expect("SK3 the Pi adapter's default session ignores a stored User conversation where enforced", enforced === "agent:default:main", enforced);
  expect("SK3 control: without enforcement the Pi adapter uses the stored default", control === userKey, control);
  for (const [name, value] of [["MINDSTONE_AGENT_RUNTIME_DIR", saved.runtime], ["MINDSTONE_AGENT_DATA_DIR", saved.data], ["MINDSTONE_AGENT_CONFIG", saved.config]]) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(runtime, { recursive: true, force: true });
}

if (failed) {
  console.log(`signed identity module checks: ${failed} failed`);
  process.exit(1);
}
console.log("signed identity module checks: all passed");
