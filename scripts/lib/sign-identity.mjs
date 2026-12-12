// A signer for signed forwarded identity (#394, docs/gateway/SIGNED_IDENTITY.md), for the gateway's smokes: what the
// Console does, standalone (node:crypto only, no build). The module checks (scripts/smoke-signed-identity-checks.mjs)
// confirm it reproduces every vector in scripts/fixtures/identity-signature-vectors.json byte for byte.
//   const keys = generateIdentityKeys();              // { privateKey: "ed25519-priv:...", publicKey: "ed25519:...", kid }
//   const header = signIdentity({ privateKey, scope: "request", method, target, body, headers });
//   fetch(url, { headers: { ...headers, ...identityHeaders }, ... }) with identityHeaders from signedHeaders(...)
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";

export const SIGNATURE_HEADER = "x-mindstone-identity-signature";
export const IDENTITY_HEADERS = ["x-mindstone-user-id", "x-mindstone-user-role", "x-mindstone-conversation-id", "x-mindstone-history", "x-mindstone-parent-message-id"];
const PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

function privateKeyObject(privateKey) {
  const match = /^ed25519-priv:([A-Za-z0-9+/=]+)$/.exec(privateKey);
  if (!match) throw new Error("private key must be ed25519-priv:<base64>");
  return createPrivateKey({ key: Buffer.concat([PKCS8_PREFIX, Buffer.from(match[1], "base64")]), format: "der", type: "pkcs8" });
}

/** The raw 32-byte public key of a private key. */
function rawPublicKey(privateKey) {
  const spki = createPublicKey(privateKeyObject(privateKey)).export({ format: "der", type: "spki" });
  return spki.subarray(spki.length - 32);
}

/** A key id: the first 8 bytes of SHA-256 over the raw public key, 16 hex. */
export function keyIdOf(privateKey) {
  return createHash("sha256").update(rawPublicKey(privateKey)).digest("hex").slice(0, 16);
}

/** A fresh test key pair, made in the test that uses it. */
export function generateIdentityKeys() {
  const { privateKey } = generateKeyPairSync("ed25519");
  const pkcs8 = privateKey.export({ format: "der", type: "pkcs8" });
  const encoded = `ed25519-priv:${pkcs8.subarray(PKCS8_PREFIX.length).toString("base64")}`;
  return { privateKey: encoded, publicKey: `ed25519:${rawPublicKey(encoded).toString("base64")}`, kid: keyIdOf(encoded) };
}

/** A request nonce: 16 random bytes, base64url (22 characters). */
export function randomNonce() {
  return randomBytes(16).toString("base64url");
}

/** The header value. `headers` holds whichever of the five identity headers are sent (absent ones are null). */
export function signIdentity({ privateKey, kid = keyIdOf(privateKey), ts = Math.floor(Date.now() / 1000), scope, nonce, method = null, target = null, body = null, model = null, headers = {} }) {
  const request = scope === "request";
  const usedNonce = request ? nonce ?? randomNonce() : null;
  const bytes = body === null || body === undefined ? null : Buffer.isBuffer(body) ? body : Buffer.from(body, "utf8");
  const bodySha256 = request && bytes && bytes.length > 0 ? createHash("sha256").update(bytes).digest("hex") : null;
  const lower = Object.fromEntries(Object.entries(headers).map(([name, value]) => [name.toLowerCase(), value]));
  const message = JSON.stringify([
    "mindstone-identity-v1", kid, ts, scope, usedNonce,
    request ? method : null, request ? target : null, bodySha256, request ? null : model ?? null,
    ...IDENTITY_HEADERS.map((name) => (lower[name] === undefined ? null : lower[name])),
  ]);
  const sig = sign(null, Buffer.from(message, "utf8"), privateKeyObject(privateKey)).toString("base64url");
  const modelText = request || model === null || model === undefined ? "" : encodeURIComponent(model);
  return `v1;kid=${kid};ts=${ts};scope=${scope};nonce=${usedNonce ?? ""};model=${modelText};sig=${sig}`;
}

/** The identity headers with their signature, ready to send. */
export function signedHeaders(options) {
  const sent = Object.fromEntries(Object.entries(options.headers ?? {}).filter(([, value]) => value !== null && value !== undefined));
  return { ...sent, [SIGNATURE_HEADER]: signIdentity(options) };
}
