#!/usr/bin/env bash
set -euo pipefail

# Microsoft Teams certificate credential smoke (#480). Non-live; nothing here is a real credential (each run makes its
# own self-signed certificates with openssl and throws them away).
#   C1 units: the certificate loader's rules (RSA 2048 and up, unencrypted PEM, the certificate and key match, dates,
#      the key file's mode), each a refusal or warning naming the setting and never the key; one file holding both;
#      a chain file in any order; the doctor's owner rule (the key is the data folder's owner's)
#   C2 units: the client assertion: alg PS256, typ JWT, x5t#S256 the certificate's SHA-256 thumbprint (computed here
#      with openssl, not by the code under test), aud the token endpoint, iss and sub the app id, a fresh jti, a 5
#      minute lifetime, a PS256 signature the certificate's public key verifies
#   C3 units: the admin write check: a certificate stands in for the secret, never both and never half, and both
#      certificate settings are host-only
#   C4 the stub plays Entra for a certificate app and refuses what Entra refuses: a tampered payload, another key,
#      another thumbprint, alg RS256, a PSS salt other than 32 bytes, an expired or over-long assertion, another aud,
#      iss or sub, a replayed jti, and a client_secret beside the assertion (so a pass below means the gateway's
#      assertion is good, not that the stub takes anything); and the connector's Test registers the key and each
#      assertion for redaction; a file token (#837) is asked only for a files host's scope and is registered too
#   C5 end to end, gateway token auth on: with only a certificate (no client secret anywhere), the connector starts
#      (its startup token), answers a message through the Bot Connector, and the Test route passes; the token requests
#      carried assertions the stub accepted and no client_secret
#   C6 Test after the app registration's certificate changed: fails in the connector's fixed wording (HTTP 401,
#      invalid_client), with no key and no assertion in it; and the admin PATCH refuses a secret beside the host's
#      certificate, half a certificate and no credential at all, while an unrelated change saves
#   C7 a secret and a certificate together, and a certificate whose key is another's, fail VISIBLY at startup
#   C8 the doctor: ready, a key file others can read, a key another user owns, a secret beside the certificate, an
#      expired certificate
#   CF a file in a 1:1 chat, with only a certificate (#837): an address with no tempauth is downloaded with a file token
#      the stub issued for the download host's scope (<origin>/.default) in the bot's tenant (CF1) or in the file's own
#      tenant, asked at that tenant's token endpoint (CF2); across a redirect to the storage host the token goes only
#      to the first host (CF3); the bot token is never sent for a file, and no token request carries a client_secret
#      (CF4); a pre-authorized address whose host refuses the token is read without it (CF5); each file's text is in
#      the stored conversation. CF0 (units): the file token's tenant endpoint (the bot's own tokenUrl, another tenant's
#      on the same host, nothing for a tenant that isn't a GUID) and its scope rule (a SharePoint host's origin only)
#   C9 no key text, no assertion and no file token in logs, status, audit, Test answers or doctor output
# Binds gateway port base+152 and stub port base+153.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cert-smoke.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cert-logs.XXXXXX")"
CERTS="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-certs.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 152))"
STUB_PORT="$((SMOKE_PORT_BASE + 153))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"
GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${stub_pid:-}" ]]; then
    kill "${stub_pid}" >/dev/null 2>&1 || true
    wait "${stub_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}" "${LOG_DIR}" "${CERTS}"
}
trap cleanup EXIT

fail() { echo "FAIL ($1): $2" >&2; exit 1; }
command -v openssl >/dev/null || fail C0 "openssl is needed to make the test certificates"
for port in "${GATEWAY_PORT}" "${STUB_PORT}"; do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then fail C0 "port ${port} is already in use"; fi
done

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export TEAMS_CERT_GATEWAY_TOKEN="teams-cert-gateway-${RAND}"
export TEAMS_CERT_ADMIN_TOKEN="teams-cert-admin-${RAND}"
export STUB_TEAMS_PORT="${STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
# CF (#837): the stub stands in for SharePoint (127.0.0.1) and for the storage host a download redirects to (localhost).
export MINDSTONE_TEAMS_STUB_FILES_ORIGIN="${STUB_URL},http://localhost:${STUB_PORT}"
export TEAMS_CERT_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_CERT_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_CERT_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="no-secret-in-this-smoke-${RAND}"
export TEAMS_STUB_URL="${STUB_URL}"
export TEAMS_CERT_DIR="${CERTS}"
ALLOWED_AAD="0f0f0f0f-1111-2222-3333-444444444444"
SERVICE_URL="${STUB_URL}/teams/"

cd "${PROJECT_ROOT}"
echo "== Teams certificate credential smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >"${LOG_DIR}/build.log" 2>&1 || { tail -20 "${LOG_DIR}/build.log"; fail C0 "the build failed"; }; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
STATUS_FILE="${RUNTIME_DATA}/connectors/teams/status.json"
# C9 scans every JSON file the gateway writes after this point (a later config save doesn't move the cutoff).
touch "${LOG_DIR}/start-marker"

# --- Test certificates (made here, never real) ---
mkcert() { # name bits days [key to reuse]
  if [[ -n "${4:-}" ]]; then
    openssl req -x509 -new -key "${CERTS}/$4.key" -out "${CERTS}/$1.crt" -days "$3" -subj "/CN=mindstone-smoke-$1" >/dev/null 2>&1
  else
    openssl req -x509 -newkey "rsa:$2" -nodes -keyout "${CERTS}/$1.key" -out "${CERTS}/$1.crt" -days "$3" -subj "/CN=mindstone-smoke-$1" >/dev/null 2>&1
  fi
  chmod 600 "${CERTS}/$1.key" 2>/dev/null || true
}
mkcert good 2048 90
mkcert other 2048 90
mkcert short 1024 90
mkcert soon 2048 5
mkcert reuse 2048 365 good   # another certificate for the same key, ending later: a different thumbprint
openssl ecparam -name prime256v1 -genkey -noout -out "${CERTS}/ec.key" >/dev/null 2>&1
openssl pkcs8 -topk8 -in "${CERTS}/good.key" -out "${CERTS}/encrypted.key" -passout pass:smoke-only -v2 aes-256-cbc >/dev/null 2>&1
cat "${CERTS}/good.crt" "${CERTS}/good.key" >"${CERTS}/both.pem"; chmod 600 "${CERTS}/both.pem"
cat "${CERTS}/other.crt" "${CERTS}/good.crt" >"${CERTS}/chain.pem"     # another certificate first, then the app's
cat "${CERTS}/other.crt" "${CERTS}/short.crt" >"${CERTS}/noleaf.pem"   # two certificates, neither the key's
cp "${CERTS}/good.key" "${CERTS}/open.key"; chmod 644 "${CERTS}/open.key"
cp "${CERTS}/good.key" "${CERTS}/locked.key"; chmod 000 "${CERTS}/locked.key"   # a key this user can't open
cat "${CERTS}/good.crt" "${CERTS}/reuse.crt" >"${CERTS}/twoforkey.pem"         # two certificates for the same key
cat "${CERTS}/reuse.crt" "${CERTS}/good.crt" >"${CERTS}/twoforkey-rev.pem"     # the same two, the later-ending one first
REUSE_X5T="$(openssl x509 -in "${CERTS}/reuse.crt" -outform der | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
export REUSE_X5T
# The thumbprint, computed by openssl: the code under test must arrive at the same value.
GOOD_X5T="$(openssl x509 -in "${CERTS}/good.crt" -outform der | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
export GOOD_X5T
[[ -n "${GOOD_X5T}" ]] || fail C0 "openssl computed no thumbprint"
# The key's base64 lines, for the leak checks (C9): none may appear outside the key file.
KEY_LINES="$(grep -v -- '-----' "${CERTS}/good.key" | head -3)"

# --- C1 to C4: units ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { constants, createHash, sign as signData, verify as verifySignature, X509Certificate, createPrivateKey } from "node:crypto";
import { readFileSync } from "node:fs";
import { clientKeyOwnerProblem, loadClientCertificate } from "./packages/mindstone-core/src/channels/client-certificate.ts";
import { teamsClientAssertion, teamsChannelConfigProblems, teamsHostOnlyChanges, teamsTenantTokenUrl, TEAMS_ASSERTION_LIFETIME_SECONDS } from "./packages/mindstone-gateway/src/connectors/teams.ts";
import { teamsFileTokenScopeOk } from "./packages/mindstone-gateway/src/connectors/teams-files.ts";

const dir = process.env.TEAMS_CERT_DIR!;
const paths = { dataDir: dir } as never;
const load = (certificateFile: string, certificateKeyFile: string, now?: Date) =>
  loadClientCertificate({ certificateFile, certificateKeyFile }, { connectorId: "teams", paths, env: {}, now });
const refused = (label: string, result: ReturnType<typeof load>, fragment: string) => {
  assert.ok(!result.ok, `C1 ${label}: should be refused`);
  assert.ok(result.error.includes(fragment), `C1 ${label}: "${result.error}" should say ${fragment}`);
  const keyText = readFileSync(`${dir}/good.key`, "utf8").split("\n").filter((line) => line && !line.startsWith("-----"));
  assert.ok(!keyText.some((line) => result.error.includes(line)), `C1 ${label}: the refusal carries key text`);
};

// C1: the loader's rules.
const good = load("good.crt", "good.key");
assert.ok(good.ok, `C1 a good certificate loads: ${!good.ok ? good.error : ""}`);
assert.deepEqual(good.warnings, [], "C1 a good certificate has no warnings");
assert.equal(good.certificate.thumbprintS256, process.env.GOOD_X5T, "C1 the thumbprint is openssl's");
assert.equal(good.certificate.keyBits, 2048);
const both = load("both.pem", "both.pem");
assert.ok(both.ok && both.certificate.thumbprintS256 === process.env.GOOD_X5T, "C1 one file holding the certificate and its key loads");
refused("a 1024-bit key", load("short.crt", "short.key"), "1024 bits: use at least 2048");
refused("an EC key", load("good.crt", "ec.key"), "EC key");
refused("an encrypted key", load("good.crt", "encrypted.key"), "is encrypted");
refused("a key that isn't the certificate's", load("good.crt", "other.key"), "don't match");
refused("a missing key file", load("good.crt", "missing.key"), "certificateKeyFile not found");
refused("a missing certificate file", load("missing.crt", "good.key"), "certificateFile not found");
refused("a key file given as the certificate", load("good.key", "good.key"), "holds no PEM certificate");
refused("a certificate given as the key", load("good.crt", "good.crt"), "holds no PEM private key");
refused("only half the settings", loadClientCertificate({ certificateFile: "good.crt" }, { connectorId: "teams", paths, env: {} }), "certificateKeyFile is missing");
const notAfter = new Date(new X509Certificate(readFileSync(`${dir}/good.crt`)).validTo);
refused("an expired certificate", load("good.crt", "good.key", new Date(notAfter.getTime() + 86_400_000)), "expired on");
refused("a certificate not valid yet", load("good.crt", "good.key", new Date(Date.now() - 86_400_000)), "isn't valid until");
const two = load("twoforkey.pem", "good.key");
assert.ok(two.ok && two.certificate.thumbprintS256 === process.env.REUSE_X5T, "C1 of two certificates for the key, the one that ends last is used");
const twoRev = load("twoforkey-rev.pem", "good.key");
assert.ok(twoRev.ok && twoRev.certificate.thumbprintS256 === process.env.REUSE_X5T, "C1 the later-ending one is used in either order");
if (process.getuid?.() !== 0) {
  refused("a key file this user can't open", load("good.crt", "locked.key"), "can't be read by this user (EACCES)");
  refused("a key file this user can't open, with the advice", load("good.crt", "locked.key"), "run it as the gateway's user");
}
const chain = load("chain.pem", "good.key");
assert.ok(chain.ok && chain.certificate.thumbprintS256 === process.env.GOOD_X5T, "C1 a chain file with another certificate first loads the app's");
refused("a chain file with none of the key's certificates", load("noleaf.pem", "good.key"), "none of the file's 2 certificates is the key's");
const owners = (key: number, data: number) => clientKeyOwnerProblem("/k", "/d", (path) => ({ uid: path === "/k" ? key : data }));
assert.equal(owners(501, 501), undefined, "C1 a key the data folder's owner owns passes the owner rule");
assert.ok(owners(0, 1000)?.includes("owned by uid 0, not uid 1000, which owns the data folder") && owners(0, 1000)?.includes("chmod 600"), "C1 a key another user owns is named, with what to do");
assert.ok(clientKeyOwnerProblem("/k", "/d", () => { throw new Error("gone"); })?.includes("can't be checked for its owner"), "C1 an owner that can't be read is said");
const soon = load("soon.crt", "soon.key");
assert.ok(soon.ok && soon.warnings.some((w) => w.includes("expires on")), "C1 a certificate ending within 30 days loads with a warning");
const open = load("good.crt", "open.key");
assert.ok(open.ok && open.warnings.some((w) => w.includes("the private key file") && w.includes("group/world-readable")), "C1 a key file others can read loads with a warning");
console.log("ok C1 certificate loader rules");

// C2: the assertion, checked against openssl's thumbprint and the certificate's own public key.
const tokenUrl = "https://login.microsoftonline.com/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/oauth2/v2.0/token";
const appId = "11111111-2222-3333-4444-555555555555";
const now = Math.floor(Date.now() / 1000);
const assertion = teamsClientAssertion(good.certificate, appId, tokenUrl, now);
const [h, p, s] = assertion.split(".");
const header = JSON.parse(Buffer.from(h!, "base64url").toString());
const claims = JSON.parse(Buffer.from(p!, "base64url").toString());
assert.deepEqual(Object.keys(header).sort(), ["alg", "typ", "x5t#S256"], "C2 the header has alg, typ and x5t#S256 only");
assert.equal(header.alg, "PS256"); assert.equal(header.typ, "JWT"); assert.equal(header["x5t#S256"], process.env.GOOD_X5T);
assert.equal(claims.aud, tokenUrl); assert.equal(claims.iss, appId); assert.equal(claims.sub, appId);
assert.equal(claims.nbf, now); assert.equal(claims.iat, now); assert.equal(claims.exp, now + 300); assert.equal(TEAMS_ASSERTION_LIFETIME_SECONDS, 300);
assert.match(claims.jti, /^[0-9a-f-]{36}$/);
// aud is the token endpoint as the URL parser writes it: a host-only tokenUrl in another case or with :443 matches.
const spelled = teamsClientAssertion(good.certificate, appId, "https://LOGIN.microsoftonline.com:443/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/oauth2/v2.0/token", now);
assert.equal(JSON.parse(Buffer.from(spelled.split(".")[1]!, "base64url").toString()).aud, tokenUrl, "C2 aud is the endpoint as the URL parser writes it");
assert.notEqual(JSON.parse(Buffer.from(teamsClientAssertion(good.certificate, appId, tokenUrl, now).split(".")[1]!, "base64url").toString()).jti, claims.jti, "C2 every assertion has its own jti");
const certKey = new X509Certificate(readFileSync(`${dir}/good.crt`)).publicKey;
// Verified with the salt PS256 requires, 32 bytes (RFC 7518 §3.5), not "any salt".
const pss = { padding: constants.RSA_PKCS1_PSS_PADDING, saltLength: 32 };
assert.ok(verifySignature("sha256", Buffer.from(`${h}.${p}`), { key: certKey, ...pss }, Buffer.from(s!, "base64url")), "C2 the certificate's public key verifies the PS256 signature, with a 32-byte salt");
assert.ok(!verifySignature("sha256", Buffer.from(`${h}.${p}`), { key: certKey, padding: constants.RSA_PKCS1_PADDING }, Buffer.from(s!, "base64url")), "C2 the signature is PSS, not PKCS#1 v1.5");
console.log("ok C2 client assertion");

// C3: the admin write check.
const ids = { appId, tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" };
const problems = (section: Record<string, unknown>) => teamsChannelConfigProblems({ ...ids, ...section }).filter((x) => !x.warning).map((x) => x.error);
assert.deepEqual(problems({ certificateFile: "a.crt", certificateKeyFile: "a.key" }), [], "C3 a certificate stands in for the client secret");
assert.ok(problems({}).some((e) => e.includes("has no client secret") && e.includes("certificateFile and certificateKeyFile")), "C3 neither is refused, naming both ways");
assert.ok(problems({ tokenFile: "secrets/teams-app.secret", certificateFile: "a.crt", certificateKeyFile: "a.key" }).some((e) => e.includes("not both")), "C3 both are refused");
assert.ok(problems({ tokenEnv: "TEAMS_SECRET", certificateFile: "a.crt", certificateKeyFile: "a.key" }).some((e) => e.includes("not both")), "C3 a secret from an environment variable beside a certificate is refused too");
assert.ok(problems({ tokenFile: "", certificateFile: "a.crt", certificateKeyFile: "a.key" }).some((e) => e.includes("not both")), "C3 an empty tokenFile beside a certificate is refused too");
assert.ok(problems({ certificateFile: "a.crt" }).some((e) => e.includes("certificateKeyFile is missing")), "C3 half a certificate is refused");
assert.ok(problems({ certificateKeyFile: "a.key" }).some((e) => e.includes("certificateFile is missing")), "C3 the other half is refused");
assert.deepEqual(teamsHostOnlyChanges({}, { certificateFile: "a.crt", certificateKeyFile: "a.key" }).sort(), ["certificateFile", "certificateKeyFile"], "C3 both certificate settings are host-only");
console.log("ok C3 admin write check");

// CF0 (#837): where a file token is asked for, and for which scope.
const entra = { tokenUrl: "https://login.microsoftonline.com/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/oauth2/v2.0/token", tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" };
assert.equal(teamsTenantTokenUrl(entra, " AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE "), entra.tokenUrl, "CF0 the bot's tenant uses the configured tokenUrl");
assert.equal(teamsTenantTokenUrl(entra, "bbbbbbbb-cccc-dddd-eeee-ffffffffffff"), "https://login.microsoftonline.com/bbbbbbbb-cccc-dddd-eeee-ffffffffffff/oauth2/v2.0/token", "CF0 another tenant's own endpoint");
for (const bad of ["common", "organizations", "../evil", "bbbbbbbb-cccc-dddd-eeee-ffffffffffff/../x", ""]) assert.equal(teamsTenantTokenUrl(entra, bad), undefined, `CF0 no token endpoint for tenant ${JSON.stringify(bad)}`);
assert.ok(teamsFileTokenScopeOk("https://contoso.sharepoint.com/.default"), "CF0 a SharePoint host's scope");
for (const bad of ["https://api.botframework.com/.default", "https://graph.microsoft.com/.default", "https://contoso.sharepoint.com.evil.com/.default", "https://contoso.sharepoint.com:8443/.default", "http://contoso.sharepoint.com/.default", "https://contoso.sharepoint.com/x/.default", "https://user@contoso.sharepoint.com/.default", "https://contoso.sharepoint.com"]) assert.ok(!teamsFileTokenScopeOk(bad), `CF0 scope refused: ${bad}`);
console.log("ok CF0 a file token's tenant endpoint and scope");
TS

STUB_TEAMS_CERT_FILE="${CERTS}/good.crt" node scripts/stub-teams-server.mjs >"${LOG_DIR}/stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 40); do curl -s "${STUB_URL}/_test/stats" >/dev/null 2>&1 && break; sleep 0.25; done

# C4: the stub refuses what Entra refuses, and takes a good assertion.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { constants, createPrivateKey, sign as signData } from "node:crypto";
import { readFileSync } from "node:fs";
import { loadClientCertificate } from "./packages/mindstone-core/src/channels/client-certificate.ts";
import { teamsClientAssertion, CLIENT_ASSERTION_TYPE, TEAMS_CONNECTOR } from "./packages/mindstone-gateway/src/connectors/teams.ts";

const dir = process.env.TEAMS_CERT_DIR!;
const stub = process.env.TEAMS_STUB_URL!;
const tokenUrl = `${stub}/tenant/oauth2/v2.0/token`;
const appId = process.env.TEAMS_CERT_APP_ID!;
const loaded = loadClientCertificate({ certificateFile: "good.crt", certificateKeyFile: "good.key" }, { connectorId: "teams", paths: { dataDir: dir } as never, env: {} });
assert.ok(loaded.ok);
const cert = loaded.certificate;
const b64 = (v: unknown) => Buffer.from(JSON.stringify(v)).toString("base64url");
const pss = { padding: constants.RSA_PKCS1_PSS_PADDING, saltLength: constants.RSA_PSS_SALTLEN_DIGEST };
const signWith = (key: unknown, header: Record<string, unknown>, claims: Record<string, unknown>, padding = pss) => {
  const input = `${b64(header)}.${b64(claims)}`;
  return `${input}.${signData("sha256", Buffer.from(input), { key: key as never, ...padding }).toString("base64url")}`;
};
const now = Math.floor(Date.now() / 1000);
const baseHeader = { alg: "PS256", typ: "JWT", "x5t#S256": cert.thumbprintS256 };
const baseClaims = () => ({ aud: tokenUrl, iss: appId, sub: appId, jti: crypto.randomUUID(), nbf: now, iat: now, exp: now + 300 });
const post = async (fields: Record<string, string>) => {
  const body = new URLSearchParams({ grant_type: "client_credentials", client_id: appId, scope: "https://api.botframework.com/.default", ...fields });
  const res = await fetch(tokenUrl, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body });
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
};
const withAssertion = (assertion: string) => post({ client_assertion_type: CLIENT_ASSERTION_TYPE, client_assertion: assertion });
const refusedFor = async (label: string, answer: Promise<{ status: number; body: Record<string, unknown> }>, reason: string) => {
  const got = await answer;
  assert.equal(got.status, 401, `C4 ${label}: expected 401, got ${got.status}`);
  assert.ok(String(got.body.error_description).includes(`(${reason})`), `C4 ${label}: refused for "${got.body.error_description}", expected ${reason}`);
};
const other = createPrivateKey(readFileSync(`${dir}/other.key`));
const good = teamsClientAssertion(cert, appId, tokenUrl, now);
const [gh, gp, gs] = good.split(".");
await refusedFor("a tampered payload", withAssertion(`${gh}.${b64({ ...JSON.parse(Buffer.from(gp!, "base64url").toString()), sub: "someone-else" })}.${gs}`), "signature");
await refusedFor("another key", withAssertion(signWith(other, baseHeader, baseClaims())), "signature");
await refusedFor("another thumbprint", withAssertion(signWith(cert.privateKey, { ...baseHeader, "x5t#S256": "AAAA" }, baseClaims())), "x5t#S256");
await refusedFor("alg RS256", withAssertion(signWith(cert.privateKey, { ...baseHeader, alg: "RS256" }, baseClaims(), { padding: constants.RSA_PKCS1_PADDING } as never)), "alg");
await refusedFor("a PSS salt other than 32 bytes", withAssertion(signWith(cert.privateKey, baseHeader, baseClaims(), { padding: constants.RSA_PKCS1_PSS_PADDING, saltLength: constants.RSA_PSS_SALTLEN_MAX_SIGN } as never)), "signature");
await refusedFor("an expired assertion", withAssertion(signWith(cert.privateKey, baseHeader, { ...baseClaims(), nbf: now - 900, iat: now - 900, exp: now - 600 })), "exp");
await refusedFor("an over-long assertion", withAssertion(signWith(cert.privateKey, baseHeader, { ...baseClaims(), exp: now + 3600 })), "lifetime");
await refusedFor("another aud", withAssertion(signWith(cert.privateKey, baseHeader, { ...baseClaims(), aud: "https://example.invalid/token" })), "aud");
await refusedFor("another iss", withAssertion(signWith(cert.privateKey, baseHeader, { ...baseClaims(), iss: "99999999-2222-3333-4444-555555555555" })), "iss");
await refusedFor("another sub", withAssertion(signWith(cert.privateKey, baseHeader, { ...baseClaims(), sub: "99999999-2222-3333-4444-555555555555" })), "sub");
await refusedFor("a client_secret beside the assertion", post({ client_secret: "x", client_assertion_type: CLIENT_ASSERTION_TYPE, client_assertion: teamsClientAssertion(cert, appId, tokenUrl) }), "client_secret sent with a certificate credential");
await refusedFor("no assertion at all", post({}), "client_assertion_type");
const fresh = teamsClientAssertion(cert, appId, tokenUrl);
assert.equal((await withAssertion(fresh)).status, 200, "C4 a good assertion gets a token");
await refusedFor("a replayed assertion", withAssertion(fresh), "jti replayed");
// The connector's Test (its probe) registers the key and the assertion it sent, so the gateway redacts both.
const registered: string[] = [];
const probe = await TEAMS_CONNECTOR.probe!({
  config: {},
  channelConfig: {
    appId, tenantId: process.env.TEAMS_CERT_TENANT_ID, certificateFile: `${dir}/good.crt`, certificateKeyFile: `${dir}/good.key`,
    tokenUrl, openIdMetadataUrl: `${stub}/v1/.well-known/openidconfiguration`,
  },
  registerSecret: (value: string) => { registered.push(value); },
} as never);
assert.ok(probe.ok, `C4 the probe passes with the certificate: ${probe.detail}`);
assert.ok(registered.some((value) => value.includes("PRIVATE KEY")), "C4 the key is registered for redaction");
assert.ok(registered.some((value) => value.startsWith("eyJhbGciOiJQUzI1NiI") && value.split(".").length === 3), "C4 the assertion sent is registered for redaction");
// #837: a file token is asked only for a files host's scope, and is registered for redaction.
const fileSecrets: string[] = [];
const fileCtx = {
  config: {},
  channelConfig: { appId, tenantId: process.env.TEAMS_CERT_TENANT_ID, certificateFile: `${dir}/good.crt`, certificateKeyFile: `${dir}/good.key`, tokenUrl, openIdMetadataUrl: `${stub}/v1/.well-known/openidconfiguration` },
  registerSecret: (value: string) => { fileSecrets.push(value); },
} as never;
assert.equal(await TEAMS_CONNECTOR.inboundFileToken!(fileCtx, "https://api.botframework.com/.default", process.env.TEAMS_CERT_TENANT_ID!), undefined, "C4 no file token for a scope that isn't a files host's");
const fileToken = await TEAMS_CONNECTOR.inboundFileToken!(fileCtx, `${stub}/.default`, process.env.TEAMS_CERT_TENANT_ID!);
assert.ok(typeof fileToken === "string" && fileToken.startsWith("stub-file-token-"), `C4 a file token for the files host's scope: ${String(fileToken).slice(0, 16)}`);
assert.ok(fileSecrets.includes(fileToken!), "C4 the file token is registered for redaction");
console.log("ok C4 the stub refuses what Entra refuses, and the key and assertion are registered for redaction");
TS

# --- C5: end to end with only a certificate ---
mkdir -p "${RUNTIME_DATA}/certs"
cp "${CERTS}/good.crt" "${RUNTIME_DATA}/certs/teams.crt"
cp "${CERTS}/good.key" "${RUNTIME_DATA}/certs/teams.key"
chmod 600 "${RUNTIME_DATA}/certs/teams.key"

write_config() { # extra json merged into channels.teams
  local extra="${1:-}"
  [[ -n "${extra}" ]] || extra='{}'
  node - "${extra}" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
const stub = process.env.TEAMS_STUB_URL;
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "TEAMS_CERT_GATEWAY_TOKEN" }, admin: { tokenEnv: "TEAMS_CERT_ADMIN_TOKEN" } };
config.session = { mode: "per_surface" };
config.channels = {
  teams: {
    enabled: true,
    appIdEnv: "TEAMS_CERT_APP_ID",
    tenantIdEnv: "TEAMS_CERT_TENANT_ID",
    certificateFile: "certs/teams.crt",
    certificateKeyFile: "certs/teams.key",
    tokenUrl: `${stub}/tenant/oauth2/v2.0/token`,
    openIdMetadataUrl: `${stub}/v1/.well-known/openidconfiguration`,
    allowedServiceUrls: [`${stub}/teams/`],
    allowedSenders: ["0f0f0f0f-1111-2222-3333-444444444444"],
    queueDrainMs: 250,
    ...JSON.parse(process.argv[2]),
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
}
start_gateway() {
  [[ -z "${gateway_pid:-}" ]] || fail C0 "a gateway is still running"
  # Each wait_for_status reads this gateway's status only: the last gateway's file (C7's "not both" error before the
  # empty-tokenFile start) would otherwise satisfy the next wait before the new connector writes its own.
  rm -f "${STATUS_FILE}"
  ./scripts/start-gateway.sh >"${LOG_DIR}/$1" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -s "${GATEWAY_URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; }
wait_for_status() {
  for _ in $(seq 1 60); do grep -q "$1" "${STATUS_FILE}" 2>/dev/null && return 0; sleep 0.25; done
  echo "actual status: $(cat "${STATUS_FILE}" 2>/dev/null || echo '<missing>')" >&2
  return 1
}
stats() { curl -s "${STUB_URL}/_test/stats"; }
BODY="${LOG_DIR}/body.json"
ADMIN=(-H "Authorization: Bearer ${TEAMS_CERT_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${TEAMS_CERT_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
call() { curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${GATEWAY_URL}$2" ${3:+--data "$3"}; }
body_check() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit((0,eval)("(b)=>" + process.argv[2])(b) ? 0 : 1)' "${BODY}" "$1" || { echo "body: $(cat "${BODY}")" >&2; fail "$2" "$3"; }; }

# C4's refusals were deliberate: from here, the gateway's own requests are counted.
REFUSED_BEFORE="$(stats | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).tokenRefusals))')"
ACCEPTED_BEFORE="$(stats | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).assertionsAccepted))')"
write_config
start_gateway gateway.log
wait_for_status '"state": "running"' || fail C5 "the connector didn't start with a certificate"
accepted_at_start="$(stats | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).assertionsAccepted - Number(process.argv[1])))' "${ACCEPTED_BEFORE}")"
[[ "${accepted_at_start}" -ge 1 ]] || fail C5 "the startup token request carried no assertion the stub accepted (stats: $(stats))"

# A message from an allowed sender, answered through the Bot Connector with the token the assertion bought.
activity="$(node -e 'console.log(JSON.stringify({type:"message",id:"m-1",timestamp:new Date().toISOString(),serviceUrl:process.argv[1],channelId:"msteams",from:{id:"29:u",name:"Pat",aadObjectId:process.argv[2]},recipient:{id:"28:"+process.env.TEAMS_CERT_APP_ID,name:"bot"},conversation:{id:"a:cert-dm",conversationType:"personal",tenantId:process.env.TEAMS_CERT_TENANT_ID},channelData:{tenant:{id:process.env.TEAMS_CERT_TENANT_ID}},text:"hello over a certificate"}))' "${SERVICE_URL}" "${ALLOWED_AAD}")"
status="$(curl -s -X POST -H 'content-type: application/json' --data "$(node -e 'console.log(JSON.stringify({target:process.argv[1],activity:JSON.parse(process.argv[2])}))' "${GATEWAY_URL}/api/messages" "${activity}")" "${STUB_URL}/_test/send" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).status))')"
[[ "${status}" == "200" ]] || fail C5 "the activity was answered ${status}"
replied=""
for _ in $(seq 1 60); do
  replied="$(curl -s "${STUB_URL}/_test/sent" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).sent.some(x=>x.conversationId==="a:cert-dm")?"yes":""))')"
  [[ -n "${replied}" ]] && break; sleep 0.25
done
[[ "${replied}" == "yes" ]] || fail C5 "no reply reached the Bot Connector"

# The Test route, with the advanced-settings permission.
[[ "$(call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" == "200" ]] || fail C5 "advanced settings"
[[ "$(call POST /admin/connectors/teams/test '{}')" == "200" ]] || fail C5 "Test answered non-200: $(cat "${BODY}")"
body_check 'b.test.ok === true && b.test.detail.includes("bot token acquired")' C5 "Test with the certificate didn't pass"
cp "${BODY}" "${LOG_DIR}/test-ok.json"
node -e 'const s=JSON.parse(process.argv[1]); process.exit(s.tokenRefusals===Number(process.argv[2]) ? 0 : 1)' "$(stats)" "${REFUSED_BEFORE}" || fail C5 "the stub refused one of the gateway's requests: $(stats)"
echo "ok C5 a certificate alone: the connector starts, answers, and passes its Test"

# --- CF: a file in a 1:1 chat is downloaded with a file token from the certificate (#837) ---
CF_GATEWAY_LOG="${LOG_DIR}/gateway.log" CF_GATEWAY_URL="${GATEWAY_URL}" CF_SERVICE_URL="${SERVICE_URL}" CF_ALLOWED_AAD="${ALLOWED_AAD}" CF_DATA="${RUNTIME_DATA}" node --input-type=module - <<'NODE' || fail CF "see above"
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
const STUB = process.env.TEAMS_STUB_URL;
const STORAGE = STUB.replace("127.0.0.1", "localhost");
const TENANT = process.env.TEAMS_CERT_TENANT_ID;
const OTHER_TENANT = "bbbbbbbb-cccc-dddd-eeee-ffffffffffff";
const SCOPE = `${STUB}/.default`;
const fail = (row, message) => { console.error(`FAIL (${row}): ${message}`); process.exit(1); };
const get = async (path) => (await fetch(`${STUB}${path}`)).json();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const walk = (dir) => readdirSync(dir).flatMap((name) => { const path = join(dir, name); return statSync(path).isDirectory() ? walk(path) : [path]; });
const stored = (needle) => walk(process.env.CF_DATA).some((path) => readFileSync(path).includes(needle));
// C4's deliberate requests (a client_secret, no assertion) came before: CF4 counts the token requests from here on.
const tokenRequestsBefore = (await get("/_test/token-requests")).requests.length;

await fetch(`${STUB}/_test/files`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ files: {
  "cf1": { body: "CF1-BODY a file in the bot's tenant\n", contentType: "text/plain" },
  "cf2": { body: "CF2-BODY a file in another tenant\n", contentType: "text/plain" },
  "cf3": { location: `${STORAGE}/sharepoint/cf3-store?tempauth=CF3-STORAGE-GRANT` },
  "cf3-store": { body: "CF3-BODY a file on the storage host\n", contentType: "text/plain" },
  "cf5": { body: "CF5-BODY a pre-authorized file whose host refuses a token\n", contentType: "text/plain", refuseBearer: true },
} }) });

/** Sends a 1:1 message with one file (its address has no tempauth unless asked); returns the first reply's text. */
async function send(row, id, fileTenant, { tempauth = false } = {}) {
  const conversation = `a:cert-file-${id}`;
  const activity = {
    type: "message", id: `m-${id}`, timestamp: new Date().toISOString(), serviceUrl: process.env.CF_SERVICE_URL, channelId: "msteams",
    from: { id: "29:u", name: "Pat", aadObjectId: process.env.CF_ALLOWED_AAD }, recipient: { id: `28:${process.env.TEAMS_CERT_APP_ID}`, name: "bot" },
    conversation: { id: conversation, conversationType: "personal", tenantId: TENANT }, channelData: { tenant: { id: TENANT } },
    text: `${row} please read this`,
    attachments: [{ contentType: "application/vnd.microsoft.teams.file.download.info", name: `${id}.txt`, content: { downloadUrl: `${STUB}/sharepoint/${id}${tempauth ? "?tempauth=CF-GRANT" : ""}`, fileType: "txt", ...(fileTenant ? { tenantId: fileTenant } : {}) } }],
  };
  const answer = await (await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${process.env.CF_GATEWAY_URL}/api/messages`, activity }) })).json();
  if (answer.status !== 200) fail(row, `the activity was answered ${answer.status}`);
  for (let i = 0; i < 120; i += 1) {
    const reply = (await get("/_test/sent")).sent.find((entry) => entry.conversationId === conversation);
    if (reply) return String(reply.body?.text ?? "");
    await sleep(250);
  }
  return fail(row, "no reply reached the Bot Connector");
}
const fileRequests = async (id) => (await get("/_test/file-requests")).requests.filter((entry) => entry.id === id);
const fileTokens = async () => (await get("/_test/file-tokens")).tokens;
const tokenFor = async (authorization) => (await fileTokens()).find((issued) => authorization === `Bearer ${issued.token}`);

// CF1: the bot's tenant. The download carried a file token issued for the download host's scope there.
{
  const reply = await send("CF1", "cf1");
  if (!reply.startsWith("Mock response")) fail("CF1", `the file wasn't read; the reply: ${JSON.stringify(reply)}`);
  const requests = await fileRequests("cf1");
  if (requests.length !== 1) fail("CF1", `${requests.length} download requests, want 1`);
  const issued = await tokenFor(requests[0].authorization);
  if (!issued || issued.scope !== SCOPE || issued.tenant !== "tenant") fail("CF1", `the download's token isn't a file token for ${SCOPE} in the bot's tenant: ${JSON.stringify(issued ?? requests[0].authorization?.slice(0, 22))}`);
  if (!stored("CF1-BODY")) fail("CF1", "the file's text isn't in the stored conversation");
  console.log("ok CF1 a file in the bot's tenant is downloaded with a file token for its host's scope");
}
// CF2: the file's own tenant, asked at that tenant's token endpoint (the stub checks the assertion's aud is that endpoint).
{
  const reply = await send("CF2", "cf2", OTHER_TENANT);
  if (!reply.startsWith("Mock response")) fail("CF2", `the file wasn't read; the reply: ${JSON.stringify(reply)}`);
  const requests = await fileRequests("cf2");
  const issued = requests.length === 1 ? await tokenFor(requests[0].authorization) : undefined;
  if (!issued || issued.scope !== SCOPE || issued.tenant !== OTHER_TENANT) fail("CF2", `the download's token isn't a file token from the file's tenant: ${JSON.stringify(issued)}`);
  if (!stored("CF2-BODY")) fail("CF2", "the file's text isn't in the stored conversation");
  console.log("ok CF2 a file in another tenant is downloaded with a token from that tenant's endpoint");
}
// CF3: a redirect to the storage host. The token goes to the download host only.
{
  const reply = await send("CF3", "cf3");
  if (!reply.startsWith("Mock response")) fail("CF3", `the file wasn't read; the reply: ${JSON.stringify(reply)}`);
  const first = await fileRequests("cf3");
  const storage = await fileRequests("cf3-store");
  if (first.length !== 1 || !(await tokenFor(first[0].authorization))) fail("CF3", "the download host's request carried no file token");
  if (storage.length !== 1) fail("CF3", `${storage.length} storage requests, want 1`);
  if (storage[0].host !== new URL(STORAGE).host) fail("CF3", `the redirect went to ${storage[0].host}, not the storage host`);
  if (storage[0].authorization !== null) fail("CF3", "the file token was sent across the redirect to the storage host");
  if (!stored("CF3-BODY")) fail("CF3", "the file's text isn't in the stored conversation");
  console.log("ok CF3 across a redirect to the storage host, the token goes only to the download host");
}
// CF4: no file request carried the bot token or anything but a file token, and no token request a client_secret.
{
  const all = (await get("/_test/file-requests")).requests.filter((entry) => entry.authorization !== null);
  for (const entry of all) if (!(await tokenFor(entry.authorization))) fail("CF4", `a file request carried something other than a file token (${entry.id})`);
  const requests = (await get("/_test/token-requests")).requests.slice(tokenRequestsBefore);
  if (requests.some((entry) => entry.credential !== "assertion")) fail("CF4", `a token request carried no assertion or a client_secret: ${JSON.stringify(requests.filter((entry) => entry.credential !== "assertion"))}`);
  const fileAsks = requests.filter((entry) => entry.scope !== "https://api.botframework.com/.default");
  if (fileAsks.length < 2 || fileAsks.some((entry) => entry.outcome !== "file")) fail("CF4", `the file token requests: ${JSON.stringify(fileAsks)}`);
  console.log("ok CF4 only file tokens go to a file's host, and every token request is a certificate's");
}
// CF5: a pre-authorized address whose host refuses the token (401) is fetched once more without it, and read.
{
  const reply = await send("CF5", "cf5", undefined, { tempauth: true });
  if (!reply.startsWith("Mock response")) fail("CF5", `the file wasn't read; the reply: ${JSON.stringify(reply)}`);
  const requests = await fileRequests("cf5");
  if (requests.length !== 2 || !(await tokenFor(requests[0].authorization)) || requests[1].authorization !== null) fail("CF5", `want a request with the file token, then one without: ${JSON.stringify(requests.map((r) => Boolean(r.authorization)))}`);
  if (!stored("CF5-BODY")) fail("CF5", "the file's text isn't in the stored conversation");
  if (!readFileSync(process.env.CF_GATEWAY_LOG, "utf8").includes("a file was read without a file token (the file token was refused)")) fail("CF5", "the gateway's log doesn't say the file token was refused");
  console.log("ok CF5 a pre-authorized file whose host refuses the token is read without it");
}
NODE
echo "ok CF a file in a 1:1 chat is downloaded with a file token from the certificate"

# --- C6: the app registration's certificate changed ---
curl -s -X POST -H 'content-type: application/json' --data "$(node -e 'console.log(JSON.stringify({pem:require("fs").readFileSync(process.argv[1],"utf8")}))' "${CERTS}/other.crt")" "${STUB_URL}/_test/cert" >/dev/null
[[ "$(call POST /admin/connectors/teams/test '{}')" == "200" ]] || fail C6 "Test answered non-200: $(cat "${BODY}")"
body_check 'b.test.ok === false && b.test.detail.includes("HTTP 401") && b.test.detail.includes("invalid_client")' C6 "Test after the certificate changed should fail with HTTP 401 invalid_client"
body_check '!b.test.detail.includes("eyJ") && !b.test.detail.includes("PRIVATE KEY")' C6 "the failed Test carries an assertion or key text"
cp "${BODY}" "${LOG_DIR}/test-fail.json"
curl -s -X POST -H 'content-type: application/json' --data "$(node -e 'console.log(JSON.stringify({pem:require("fs").readFileSync(process.argv[1],"utf8")}))' "${CERTS}/good.crt")" "${STUB_URL}/_test/cert" >/dev/null
patch() { call PATCH /admin/config/channels "$1"; }
[[ "$(patch '{"teams":{"tokenFile":"secrets/teams-app.secret"}}')" == "422" ]] || fail C6 "a secret beside the host's certificate was saved: $(cat "${BODY}")"
body_check 'JSON.stringify(b).includes("not both")' C6 "the refusal doesn't say not both"
[[ "$(patch '{"teams":{"certificateKeyFile":null}}')" == "422" ]] || fail C6 "removing only the key setting was saved: $(cat "${BODY}")"
[[ "$(patch '{"teams":{"certificateFile":null,"certificateKeyFile":null}}')" == "422" ]] || fail C6 "removing the certificate with no secret was saved: $(cat "${BODY}")"
body_check 'JSON.stringify(b).includes("has no client secret")' C6 "the refusal doesn't say there is no credential"
[[ "$(patch '{"teams":{"allowedSenders":["0f0f0f0f-1111-2222-3333-444444444444","0f0f0f0f-1111-2222-3333-555555555555"]}}')" == "200" ]] || fail C6 "an unrelated change was refused: $(cat "${BODY}")"
node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).channels.teams; process.exit(c.certificateFile && c.certificateKeyFile && c.tokenFile === undefined && c.allowedSenders.length === 2 ? 0 : 1)' "${RUNTIME_DATA}/config.json" || fail C6 "the saved section isn't the certificate section with the change"
echo "ok C6 a changed certificate fails the Test in fixed wording; the admin PATCH keeps the certificate section whole"

# --- C8 (part): the doctor on the running setup ---
doctor() { node packages/mindstone-cli/dist/index.js doctor </dev/null 2>&1 || true; }
doctor >"${LOG_DIR}/doctor-ready.txt"
grep -q "connector.teams.certificate: Teams certificate is ready" "${LOG_DIR}/doctor-ready.txt" || { grep -n "teams" "${LOG_DIR}/doctor-ready.txt" >&2; fail C8 "the doctor doesn't say the certificate is ready"; }
# A fixed string after --: a base64url thumbprint can begin with "-", which grep would read as an option.
grep -qF -- "${GOOD_X5T}" "${LOG_DIR}/doctor-ready.txt" || fail C8 "the doctor doesn't name the thumbprint"
chmod 644 "${RUNTIME_DATA}/certs/teams.key"
doctor >"${LOG_DIR}/doctor-open.txt"
grep -q "connector.teams.certificate: Teams certificate works, with a warning" "${LOG_DIR}/doctor-open.txt" && grep -q "group/world-readable" "${LOG_DIR}/doctor-open.txt" || fail C8 "the doctor doesn't warn about a key file others can read"
chmod 600 "${RUNTIME_DATA}/certs/teams.key"
stop_gateway

# --- C7: what fails visibly at startup ---
write_config '{"tokenEnv":"STUB_TEAMS_APP_PASSWORD"}'
start_gateway gateway-both.log
wait_for_status '"state": "error"' || fail C7 "a secret and a certificate together didn't fail at startup"
grep -q "not both" "${STATUS_FILE}" || fail C7 "the startup error doesn't say not both: $(cat "${STATUS_FILE}")"
stop_gateway
write_config '{"tokenFile":""}'
start_gateway gateway-empty.log
wait_for_status '"state": "error"' || fail C7 "an empty tokenFile beside a certificate didn't fail at startup"
grep -q "not both" "${STATUS_FILE}" || fail C7 "the empty tokenFile's startup error doesn't say not both: $(cat "${STATUS_FILE}")"
stop_gateway
cp "${CERTS}/other.key" "${RUNTIME_DATA}/certs/teams.key"; chmod 600 "${RUNTIME_DATA}/certs/teams.key"
write_config
start_gateway gateway-mismatch.log
wait_for_status '"state": "error"' || fail C7 "a key that isn't the certificate's didn't fail at startup"
grep -q "don't match" "${STATUS_FILE}" || fail C7 "the startup error doesn't say the certificate and key don't match: $(cat "${STATUS_FILE}")"
stop_gateway
echo "ok C7 a secret with a certificate, and a mismatched key, fail visibly at startup"

# --- C8: the doctor's owner check and an expired certificate (units on the doctor itself) ---
cp "${CERTS}/good.key" "${RUNTIME_DATA}/certs/teams.key"; chmod 600 "${RUNTIME_DATA}/certs/teams.key"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { getMindStoneDoctorReport } from "./packages/mindstone-core/src/doctor/index.ts";
const line = () => getMindStoneDoctorReport({ env: process.env }).checks.find((c) => c.id === "connector.teams.certificate");
const ready = line();
assert.equal(ready?.severity, "pass", `C8 ready: ${JSON.stringify(ready)}`);
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const { readFileSync, writeFileSync } = await import("node:fs");
const original = readFileSync(configPath, "utf8");
const withSecret = JSON.parse(original);
withSecret.channels.teams.tokenFile = "secrets/teams-app.secret";
writeFileSync(configPath, JSON.stringify(withSecret));
const both = line();
writeFileSync(configPath, original);
assert.equal(both?.severity, "fail", `C8 a secret beside the certificate fails: ${JSON.stringify(both)}`);
assert.ok(both?.detail?.includes("not both") && both.detail.includes("remove tokenFile and tokenEnv"), `C8 the doctor says what to remove: ${both?.detail}`);
const withEnv = JSON.parse(original);
withEnv.channels.teams.tokenEnv = "TEAMS_SECRET";
writeFileSync(configPath, JSON.stringify(withEnv));
const bothEnv = line();
writeFileSync(configPath, original);
assert.equal(bothEnv?.severity, "fail", `C8 a secret from an environment variable beside the certificate fails too: ${JSON.stringify(bothEnv)}`);
const withEmpty = JSON.parse(original);
withEmpty.channels.teams.tokenFile = "";
writeFileSync(configPath, JSON.stringify(withEmpty));
const bothEmpty = line();
writeFileSync(configPath, original);
assert.equal(bothEmpty?.severity, "fail", `C8 an empty tokenFile beside the certificate fails, as the connector refuses it: ${JSON.stringify(bothEmpty)}`);
// A key file the doctor's user can't open is a failure line, never a crash of the whole doctor.
const { chmodSync } = await import("node:fs");
const keyFile = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/certs/teams.key`;
if (process.getuid?.() !== 0) {
  chmodSync(keyFile, 0o000);
  let locked;
  try { locked = line(); } finally { chmodSync(keyFile, 0o600); }
  assert.equal(locked?.severity, "fail", `C8 an unreadable key file is a failure line: ${JSON.stringify(locked)}`);
  assert.ok(locked?.detail?.includes("can't be read by this user"), `C8 it says why: ${locked?.detail}`);
}
// The doctor checks the key's owner against the data folder's (a file another user owns can't be made without root,
// so the owner lookup is the doctor's own option here).
const keyPathSeen: string[] = [];
const dataDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone`;
const notMine = getMindStoneDoctorReport({ env: process.env, fileOwner: (path) => {
  keyPathSeen.push(path);
  if (path.endsWith("certs/teams.key")) return { uid: 0 };
  if (path.replace(/\/+$/, "") === dataDir) return { uid: 1000 };
  throw new Error(`the owner rule asked about ${path}`);
} }).checks.find((c) => c.id === "connector.teams.certificate");
assert.equal(notMine?.severity, "warn", `C8 a key another user owns is a warning: ${JSON.stringify(notMine)}`);
assert.ok(notMine?.detail?.includes("owned by uid 0, not uid 1000, which owns the data folder"), `C8 the owner warning names both: ${notMine?.detail}`);
assert.ok(keyPathSeen.some((path) => path.endsWith("certs/teams.key")), "C8 the owner lookup was asked about the key file");
assert.ok(keyPathSeen.some((path) => path.replace(/\/+$/, "") === dataDir), "C8 and compared it with the data folder's owner");
const RealDate = Date;
const later = new RealDate(RealDate.now() + 400 * 86_400_000);
// The doctor reads "now" from the clock: a year on, the 90-day certificate has expired.
globalThis.Date = class extends RealDate { constructor(...args: unknown[]) { super(...(args.length ? args : [later.getTime()]) as []); } static now() { return later.getTime(); } } as DateConstructor;
const expired = line();
globalThis.Date = RealDate;
assert.equal(expired?.severity, "fail", `C8 an expired certificate fails: ${JSON.stringify(expired)}`);
assert.ok(expired?.detail?.includes("expired on"), "C8 the doctor says when it expired");
console.log("ok C8 the doctor: ready, others can read the key, a key another user owns, a secret beside the certificate, expired");
TS

# --- C9: no key text and no assertion anywhere they could leak ---
leak_scan=("${LOG_DIR}"/gateway*.log "${LOG_DIR}"/doctor-*.txt "${LOG_DIR}"/test-*.json "${STATUS_FILE}")
[[ -f "${RUNTIME_DATA}/admin/audit.jsonl" ]] || fail C9 "no admin audit was written"
leak_scan+=("${RUNTIME_DATA}/admin/audit.jsonl")
while IFS= read -r file; do leak_scan+=("${file}"); done < <(find "${RUNTIME_DATA}" -name '*.json*' -newer "${LOG_DIR}/start-marker" -not -path '*/certs/*' 2>/dev/null)
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  for file in "${leak_scan[@]}"; do [[ -f "${file}" ]] && grep -qF -- "${line}" "${file}" && fail C9 "key text is in ${file}"; done
done <<<"${KEY_LINES}"
for file in "${leak_scan[@]}"; do
  [[ -f "${file}" ]] || continue
  # Every assertion's header starts with this (base64url of {"alg":"PS256").
  grep -qF "eyJhbGciOiJQUzI1NiI" "${file}" && fail C9 "an assertion is in ${file}"
  grep -qF "BEGIN PRIVATE KEY" "${file}" && fail C9 "a key block is in ${file}"
  grep -qF "stub-file-token-" "${file}" && fail C9 "a file token (#837) is in ${file}"
done
[[ ${#leak_scan[@]} -ge 12 ]] || fail C9 "only ${#leak_scan[@]} files to scan: the scan lost its files"
echo "ok C9 no key text, no assertion and no file token in logs, status, audit, Test answers or doctor output (${#leak_scan[@]} files)"

echo "Teams certificate credential smoke test passed."
