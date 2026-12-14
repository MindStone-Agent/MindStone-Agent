#!/usr/bin/env node
// Test vectors for signed forwarded identity (#394), the contract in docs/gateway/SIGNED_IDENTITY.md.
// Every value is fixed (keys from fixed seeds, timestamps, nonces), and Ed25519 signatures are deterministic, so the
// file regenerates byte for byte. The gateway's checks and the Console's signer both read the committed file.
//   node scripts/gen-identity-signature-vectors.mjs           write scripts/fixtures/identity-signature-vectors.json
//   node scripts/gen-identity-signature-vectors.mjs --check   exit 1 when the committed file differs from a fresh run
// Needs the built core (npm run build:mindstone): the keys go through core's Ed25519 helper (packs/signing.ts).
import { createHash, createPublicKey, sign, verify } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const OUT = join(ROOT, "scripts/fixtures/identity-signature-vectors.json");
const { privateKeyFromString, publicKeyFromString, sha256Hex } = await import(join(ROOT, "packages/mindstone-core/dist/packs/signing.js"));

const VERSION = "mindstone-identity-v1";
const HEADER_VERSION = "v1";
/** The five forwarded headers, in the order the canonical message lists them. */
const IDENTITY_HEADERS = ["x-mindstone-user-id", "x-mindstone-user-role", "x-mindstone-conversation-id", "x-mindstone-history", "x-mindstone-parent-message-id"];
/** LibreChat's parent id for a conversation's first message. */
const NO_PARENT = "00000000-0000-0000-0000-000000000000";

const b64url = (bytes) => Buffer.from(bytes).toString("base64url");

/** A key pair from a fixed seed: the seed is the SHA-256 of a label, so anyone can rebuild it. */
function keyFromLabel(label) {
  const seed = createHash("sha256").update(label, "utf8").digest();
  const privateKey = `ed25519-priv:${seed.toString("base64")}`;
  const spki = createPublicKey(privateKeyFromString(privateKey)).export({ format: "der", type: "spki" });
  const raw = spki.subarray(spki.length - 32);
  const publicKey = `ed25519:${raw.toString("base64")}`;
  publicKeyFromString(publicKey); // the helper reads it back
  const kid = createHash("sha256").update(raw).digest("hex").slice(0, 16);
  return { seedLabel: label, privateKey, publicKey, kid };
}

const KEYS = {
  A: keyFromLabel("mindstone-identity-v1 test key A"),
  B: keyFromLabel("mindstone-identity-v1 test key B"),
  unknown: keyFromLabel("mindstone-identity-v1 test key not configured"),
};

/** The canonical message: JSON of a fixed-order array; absent is null, an empty header stays "". */
function canonicalMessage({ kid, ts, scope, nonce, method, target, bodySha256, model, headers }) {
  return JSON.stringify([VERSION, kid, ts, scope, nonce, method, target, bodySha256, model, ...IDENTITY_HEADERS.map((name) => headers[name] ?? null)]);
}

function headerValue({ kid, ts, scope, nonce, model, sig }) {
  return `${HEADER_VERSION};kid=${kid};ts=${ts};scope=${scope};nonce=${nonce ?? ""};model=${model === null ? "" : encodeURIComponent(model)};sig=${sig}`;
}

function bodyDigest(bodyBase64) {
  if (bodyBase64 === null) return null;
  const bytes = Buffer.from(bodyBase64, "base64");
  return bytes.length === 0 ? null : sha256Hex(bytes);
}

/** One signed request: what the signer is given, the message it signs, the signature and the header it sends. */
function vector(name, note, keyId, input) {
  const key = KEYS[keyId];
  const chat = input.scope === "chat";
  const fields = {
    kid: key.kid,
    ts: input.ts,
    scope: input.scope,
    nonce: chat ? null : input.nonce,
    method: chat ? null : input.method,
    target: chat ? null : input.target,
    bodySha256: chat ? null : bodyDigest(input.bodyBase64),
    model: chat ? input.model : null,
    headers: input.headers,
  };
  const message = canonicalMessage(fields);
  const signature = sign(null, Buffer.from(message, "utf8"), privateKeyFromString(key.privateKey));
  if (!verify(null, Buffer.from(message, "utf8"), publicKeyFromString(key.publicKey), signature)) throw new Error(`${name}: does not verify`);
  const sig = b64url(signature);
  return {
    name,
    note,
    key: keyId,
    input: {
      ts: input.ts,
      scope: input.scope,
      nonce: fields.nonce,
      method: fields.method,
      target: fields.target,
      bodyBase64: chat ? null : input.bodyBase64,
      model: fields.model,
      headers: Object.fromEntries(IDENTITY_HEADERS.map((header) => [header, input.headers[header] ?? null])),
    },
    bodySha256: fields.bodySha256,
    message,
    signature: sig,
    header: headerValue({ ...fields, sig }),
  };
}

const TS = 1765500000;
const ADMIN = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b8c9", "x-mindstone-user-role": "ADMIN" };
const USER = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b8ca", "x-mindstone-user-role": "USER" };
const json = (value) => Buffer.from(JSON.stringify(value), "utf8").toString("base64");

const vectors = [
  vector("chat-admin-turn", "An Admin's chat turn: every header present, the first message of a conversation.", "A", {
    ts: TS, scope: "chat", model: "mindstone/default",
    headers: { ...ADMIN, "x-mindstone-conversation-id": "3f0c2b9e-8d1a-4c57-9e0b-6a2f1d4c8b7e", "x-mindstone-history": "full", "x-mindstone-parent-message-id": NO_PARENT },
  }),
  vector("chat-user-turn-later-message", "A User's chat turn later in a conversation (a real parent id).", "A", {
    ts: TS + 7, scope: "chat", model: "mindstone/research",
    headers: { ...USER, "x-mindstone-conversation-id": "a1b2c3d4-0000-4000-8000-000000000001", "x-mindstone-history": "full", "x-mindstone-parent-message-id": "9b8a7c6d-1111-4222-8333-444455556666" },
  }),
  vector("chat-model-list", "The model menu (GET /v1/models): no model and no conversation, so both are null.", "A", {
    ts: TS, scope: "chat", model: null, headers: { ...USER },
  }),
  vector("chat-blank-role", "A role header sent empty: signed as \"\", never as null (an absent role is the install caller).", "A", {
    ts: TS, scope: "chat", model: "mindstone/default",
    headers: { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b8cb", "x-mindstone-user-role": "", "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000002" },
  }),
  vector("chat-model-needs-encoding", "A model name with characters the header percent-encodes (a space, a semicolon, a non-ASCII letter).", "A", {
    ts: TS, scope: "chat", model: "mindstone/agent one;é",
    headers: { ...ADMIN, "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000003" },
  }),
  vector("chat-second-key", "The same kind of turn signed with the second accepted key (key rotation keeps two).", "B", {
    ts: TS, scope: "chat", model: "mindstone/default",
    headers: { ...USER, "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000004" },
  }),
  vector("request-admin-status", "The Console's status read: a fixed identity, no body (digest null).", "A", {
    ts: TS, scope: "request", nonce: "AAECAwQFBgcICQoLDA0ODw", method: "GET", target: "/admin/status", bodyBase64: null,
    headers: { "x-mindstone-user-id": "mindstone-console", "x-mindstone-user-role": "admin" },
  }),
  vector("request-admin-status-second-load", "The same read a moment later: only the nonce differs, so the message is new.", "A", {
    ts: TS, scope: "request", nonce: "EBESExQVFhcYGRobHB0eHw", method: "GET", target: "/admin/status", bodyBase64: null,
    headers: { "x-mindstone-user-id": "mindstone-console", "x-mindstone-user-role": "admin" },
  }),
  vector("request-usage-with-query", "A User's own usage: the query is part of the target.", "A", {
    ts: TS, scope: "request", nonce: "ICEiIyQlJicoKSorLC0uLw", method: "GET", target: "/admin/usage?from=2026-12-01&to=2026-12-12&group=day", bodyBase64: null,
    headers: { ...USER },
  }),
  vector("request-config-patch-body", "An Admin's config write: the digest is over the exact body bytes.", "A", {
    ts: TS, scope: "request", nonce: "MDEyMzQ1Njc4OTo7PD0-Pw", method: "PATCH", target: "/admin/config/agents", bodyBase64: json({ default: { description: "The house agent" } }),
    headers: { ...ADMIN },
  }),
  vector("request-plan-delete-encoded-path", "Clearing a conversation's plan: a percent-encoded path segment is signed as sent.", "A", {
    ts: TS, scope: "request", nonce: "QEFCQ0RFRkdISUpLTE1OTw", method: "DELETE", target: "/admin/conversations/conv%2Fwith%20slash/plan", bodyBase64: null,
    headers: { ...USER, "x-mindstone-conversation-id": "conv/with slash" },
  }),
  vector("request-empty-body", "A POST with a zero-byte body: the digest is null, as with no body.", "A", {
    ts: TS, scope: "request", nonce: "UFFSU1RVVldYWVpbXF1eXw", method: "POST", target: "/admin/updates/check", bodyBase64: "",
    headers: { ...ADMIN },
  }),
  vector("request-model-list", "The caller's own model list from a Console route: GET /v1/models takes either scope.", "B", {
    ts: TS, scope: "request", nonce: "YGFiY2RlZmdoaWprbG1ubw", method: "GET", target: "/v1/models", bodyBase64: null,
    headers: { ...USER },
  }),
];

const byName = Object.fromEntries(vectors.map((v) => [v.name, v]));

/**
 * A request as the gateway sees it, built from a vector with one change, and the result a verifier must give at `now`.
 * Only the format, the signature and the window are covered here; route scope, the nonce set and the restart rule are
 * gateway state, tested there.
 */
function negative(name, note, of, change, expect) {
  const base = byName[of];
  const request = {
    header: base.header,
    method: base.input.method ?? (base.input.model === null ? "GET" : "POST"),
    target: base.input.target ?? (base.input.model === null ? "/v1/models" : "/v1/chat/completions"),
    bodyBase64: base.input.bodyBase64,
    headers: { ...base.input.headers },
    now: base.input.ts,
  };
  change(request);
  return { name, note, of, request, expect };
}

const setField = (field, value) => (r) => { r.header = r.header.replace(new RegExp(`;${field}=[^;]*`), `;${field}=${value}`); };
const INVALID = "identity_signature_invalid";
const EXPIRED = "identity_signature_expired";
const sigOf = (header) => header.slice(header.indexOf(";sig=") + 5);

const negatives = [
  negative("tampered-user-id", "Another user id under the same signature.", "chat-admin-turn", (r) => { r.headers["x-mindstone-user-id"] = "6650f1c2a9b3e4d5f6a7b8ca"; }, INVALID),
  negative("tampered-role", "The role raised to ADMIN.", "chat-user-turn-later-message", (r) => { r.headers["x-mindstone-user-role"] = "ADMIN"; }, INVALID),
  negative("role-case-changed", "The role in another case: values are signed exactly.", "chat-user-turn-later-message", (r) => { r.headers["x-mindstone-user-role"] = "user"; }, INVALID),
  negative("tampered-conversation", "Another conversation.", "chat-admin-turn", (r) => { r.headers["x-mindstone-conversation-id"] = "3f0c2b9e-8d1a-4c57-9e0b-6a2f1d4c8b7f"; }, INVALID),
  negative("history-removed", "The history header dropped.", "chat-admin-turn", (r) => { r.headers["x-mindstone-history"] = null; }, INVALID),
  negative("parent-changed", "The parent id changed, which would make a later message look like the first.", "chat-user-turn-later-message", (r) => { r.headers["x-mindstone-parent-message-id"] = NO_PARENT; }, INVALID),
  negative("blank-role-removed", "The empty role header removed: absent (null) is not empty (\"\").", "chat-blank-role", (r) => { r.headers["x-mindstone-user-role"] = null; }, INVALID),
  negative("header-added-where-absent", "An empty conversation header added where the signer sent none.", "request-admin-status", (r) => { r.headers["x-mindstone-conversation-id"] = ""; }, INVALID),
  negative("tampered-model", "Another model under the same signature.", "chat-admin-turn", setField("model", "mindstone%2Fresearch"), INVALID),
  negative("model-emptied", "The model emptied: an empty model= is null, which is another message.", "chat-admin-turn", setField("model", ""), INVALID),
  negative("model-malformed-percent", "A model whose percent-decoding fails.", "chat-admin-turn", setField("model", "mindstone%2Fdefault%E0%A4%A"), INVALID),
  negative("model-not-canonical", "A model encoded another way than encodeURIComponent would (%6D for m).", "chat-admin-turn", setField("model", "%6Dindstone%2Fdefault"), INVALID),
  negative("tampered-ts", "The timestamp moved one second.", "chat-admin-turn", (r) => { setField("ts", String(TS + 1))(r); }, INVALID),
  negative("ts-leading-zero", "A timestamp with a leading zero.", "chat-admin-turn", setField("ts", `0${TS}`), INVALID),
  negative("unknown-kid", "A key id no configured key has.", "chat-admin-turn", setField("kid", KEYS.unknown.kid), INVALID),
  negative("kid-uppercase", "The key id in upper case.", "chat-admin-turn", setField("kid", KEYS.A.kid.toUpperCase()), INVALID),
  negative("kid-of-other-key", "The other accepted key's id on a signature made with the first.", "chat-admin-turn", setField("kid", KEYS.B.kid), INVALID),
  negative("scope-swapped", "A chat signature presented as request scope.", "chat-admin-turn", setField("scope", "request"), INVALID),
  negative("nonce-on-chat", "A nonce on a chat signature.", "chat-admin-turn", setField("nonce", "AAECAwQFBgcICQoLDA0ODw"), INVALID),
  negative("nonce-missing-on-request", "No nonce on a request signature.", "request-admin-status", setField("nonce", ""), INVALID),
  negative("nonce-short", "A 21-character nonce.", "request-admin-status", setField("nonce", "AAECAwQFBgcICQoLDA0OD"), INVALID),
  negative("model-on-request", "A model on a request signature.", "request-admin-status", setField("model", "mindstone%2Fdefault"), INVALID),
  negative("sig-padded", "The signature with base64 padding.", "chat-admin-turn", (r) => { r.header = `${r.header}==`; }, INVALID),
  negative("sig-short", "An 85-character signature.", "chat-admin-turn", (r) => { r.header = r.header.slice(0, -1); }, INVALID),
  negative("sig-not-canonical", "The last signature character with its unused bits set: the same bytes, another string.", "chat-admin-turn", (r) => {
    const sig = sigOf(r.header);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const last = alphabet.indexOf(sig[sig.length - 1]);
    r.header = r.header.slice(0, -1) + alphabet[last | 1];
  }, INVALID),
  negative("sig-flipped", "One signature character changed.", "chat-admin-turn", (r) => {
    const sig = sigOf(r.header);
    r.header = r.header.slice(0, r.header.length - sig.length) + (sig[0] === "A" ? "B" : "A") + sig.slice(1);
  }, INVALID),
  negative("fields-reordered", "The same fields in another order.", "chat-admin-turn", (r) => {
    const parts = r.header.split(";");
    [parts[2], parts[3]] = [parts[3], parts[2]];
    r.header = parts.join(";");
  }, INVALID),
  negative("field-repeated", "A field given twice.", "chat-admin-turn", (r) => { r.header = r.header.replace(";sig=", `;ts=${TS};sig=`); }, INVALID),
  negative("space-after-separator", "Whitespace inside the header.", "chat-admin-turn", (r) => { r.header = r.header.replace(";ts=", "; ts="); }, INVALID),
  negative("other-version", "A version this gateway doesn't know.", "chat-admin-turn", (r) => { r.header = `v2${r.header.slice(2)}`; }, INVALID),
  negative("two-headers-joined", "Two signature headers, which Node joins with a comma.", "chat-admin-turn", (r) => { r.header = `${r.header}, ${r.header}`; }, INVALID),
  negative("tampered-method", "Another method.", "request-config-patch-body", (r) => { r.method = "PUT"; }, INVALID),
  negative("tampered-path", "Another path.", "request-config-patch-body", (r) => { r.target = "/admin/config/channels"; }, INVALID),
  negative("tampered-query", "Another query.", "request-usage-with-query", (r) => { r.target = "/admin/usage?from=2026-01-01&to=2026-12-12&group=day"; }, INVALID),
  negative("query-dropped", "The query removed.", "request-usage-with-query", (r) => { r.target = "/admin/usage"; }, INVALID),
  negative("path-decoded", "The encoded path segment sent decoded.", "request-plan-delete-encoded-path", (r) => { r.target = "/admin/conversations/conv/with slash/plan"; }, INVALID),
  negative("tampered-body-byte", "One body byte changed.", "request-config-patch-body", (r) => {
    const body = Buffer.from(r.bodyBase64, "base64");
    body[body.length - 3] ^= 0x01;
    r.bodyBase64 = body.toString("base64");
  }, INVALID),
  negative("body-added", "A body sent with a request signed with none.", "request-admin-status", (r) => { r.bodyBase64 = json({}); }, INVALID),
  negative("chat-past-window", "A chat signature 301 seconds old.", "chat-admin-turn", (r) => { r.now = TS + 301; }, EXPIRED),
  negative("chat-future-window", "A chat signature 31 seconds ahead of the gateway's clock.", "chat-admin-turn", (r) => { r.now = TS - 31; }, EXPIRED),
  negative("request-past-window", "A request signature 31 seconds old.", "request-admin-status", (r) => { r.now = TS + 31; }, EXPIRED),
  negative("request-future-window", "A request signature 3 seconds ahead of the gateway's clock.", "request-admin-status", (r) => { r.now = TS - 3; }, EXPIRED),
];

/**
 * A request validly signed over identity values the gateway would change before acting on them (it trims every value,
 * and normalises a user id with NFKC and drops whitespace, control and format characters). The signature verifies
 * over the bytes as sent, so the gateway refuses the values instead: it never verifies one form and acts on another.
 */
function signedNegative(name, note, input, expect = INVALID) {
  const v = vector(name, note, "A", input);
  return {
    name,
    note,
    of: null,
    request: {
      header: v.header,
      method: v.input.method ?? (v.input.model === null ? "GET" : "POST"),
      target: v.input.target ?? (v.input.model === null ? "/v1/models" : "/v1/chat/completions"),
      bodyBase64: v.input.bodyBase64,
      headers: v.input.headers,
      now: v.input.ts,
    },
    expect,
  };
}
const PLAIN = "6650f1c2a9b3e4d5f6a7b8ca";
const chatWith = (headers) => ({ ts: TS, scope: "chat", model: "mindstone/default", headers: { "x-mindstone-user-role": "USER", "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000005", ...headers } });
negatives.push(
  signedNegative("signed-user-id-trailing-nbsp", "A signed user id with a trailing no-break space, which the gateway's trim would take off.", chatWith({ "x-mindstone-user-id": `${PLAIN}\u00a0` })),
  signedNegative("signed-user-id-trailing-ideographic-space", "A signed user id with a trailing ideographic space (U+3000).", chatWith({ "x-mindstone-user-id": `${PLAIN}\u3000` })),
  signedNegative("signed-user-id-full-width", "A signed user id in full-width characters, which NFKC folds to the plain id.", chatWith({ "x-mindstone-user-id": [...PLAIN].map((c) => String.fromCodePoint(c.codePointAt(0) + 0xfee0)).join("") })),
  signedNegative("signed-user-id-superscript", "A signed user id ending in a superscript two (U+00B2), which NFKC folds to 2.", chatWith({ "x-mindstone-user-id": `${PLAIN.slice(0, -1)}\u00b2` })),
  signedNegative("signed-user-id-zero-width", "A signed user id with a zero-width space inside it (a format character).", chatWith({ "x-mindstone-user-id": `${PLAIN.slice(0, 12)}\u200b${PLAIN.slice(12)}` })),
  signedNegative("signed-user-id-inner-space", "A signed user id with a space inside it.", chatWith({ "x-mindstone-user-id": `${PLAIN.slice(0, 12)} ${PLAIN.slice(12)}` })),
  signedNegative("signed-role-trailing-nbsp", "A signed role with a trailing no-break space.", chatWith({ "x-mindstone-user-id": PLAIN, "x-mindstone-user-role": "USER\u00a0" })),
  signedNegative("signed-role-full-width", "A signed role in full-width letters.", chatWith({ "x-mindstone-user-id": PLAIN, "x-mindstone-user-role": "ＡＤＭＩＮ" })),
  signedNegative("signed-conversation-trailing-nbsp", "A signed conversation id with a trailing no-break space.", chatWith({ "x-mindstone-user-id": PLAIN, "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000005\u00a0" })),
  signedNegative("signed-user-id-without-role", "A signed user id with no role header: never the install caller acting for that user.", { ts: TS, scope: "chat", model: "mindstone/default", headers: { "x-mindstone-user-id": PLAIN, "x-mindstone-conversation-id": "c0ffee00-0000-4000-8000-000000000006" } }),
  signedNegative("signed-history-leading-nbsp", "A signed history header with a leading no-break space.", chatWith({ "x-mindstone-user-id": PLAIN, "x-mindstone-history": "\u00a0full" })),
);

/** Window edges that must still verify. */
const accepted = [
  { name: "chat-oldest", of: "chat-admin-turn", now: TS + 300 },
  { name: "chat-newest", of: "chat-admin-turn", now: TS - 30 },
  { name: "request-oldest", of: "request-admin-status", now: TS + 30 },
  { name: "request-newest", of: "request-admin-status", now: TS - 2 },
];

const file = {
  format: VERSION,
  about: "Test vectors for signed forwarded identity. The contract is docs/gateway/SIGNED_IDENTITY.md. Generated by scripts/gen-identity-signature-vectors.mjs; do not edit by hand. Keys are test keys from public seeds: never configure them on an install.",
  identityHeaders: IDENTITY_HEADERS,
  keys: KEYS,
  accepted: ["A", "B"],
  vectors,
  acceptedAtWindowEdges: accepted,
  negatives,
};

const text = `${JSON.stringify(file, null, 2)}\n`;
if (process.argv.includes("--check")) {
  let committed = "";
  try {
    committed = readFileSync(OUT, "utf8");
  } catch {
    // Missing counts as different.
  }
  if (committed !== text) {
    console.error("scripts/fixtures/identity-signature-vectors.json differs from a fresh run of the generator");
    process.exit(1);
  }
  console.log(`identity signature vectors: up to date (${vectors.length} vectors, ${negatives.length} negatives)`);
} else {
  writeFileSync(OUT, text);
  console.log(`wrote ${OUT}: ${vectors.length} vectors, ${negatives.length} negatives`);
}
