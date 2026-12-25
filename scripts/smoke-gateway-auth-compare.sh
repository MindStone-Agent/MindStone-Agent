#!/usr/bin/env bash
# Checks that the gateway's token and password comparison goes through secretsMatch (SHA-256 digests
# compared with timingSafeEqual) and that its answers are right. Timing itself can't be asserted in a
# test, so two kinds of check run: behaviour (the answers) and structure (the source calls the helper
# and timingSafeEqual, and no `===` against the expected secret remains). No gateway is started.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Gateway auth comparison check =="
npx tsc -b packages/mindstone-core >/dev/null
node --input-type=module <<'NODE'
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { secretsMatch, decideGatewayAuth } from "./packages/mindstone-core/dist/security/gateway-auth.js";

const check = (name, fn) => { fn(); console.log(`ok  ${name}`); };
const token = { enabled: true, mode: "token", token: "correct-horse-battery" };
const password = { enabled: true, mode: "password", password: "pw-correct-horse" };

check("behaviour: equal values match", () => assert.equal(secretsMatch("abc123", "abc123"), true));
check("behaviour: same-length different values fail", () => assert.equal(secretsMatch("abc123", "abc124"), false));
check("behaviour: different lengths fail (prefix and longer)", () => {
  assert.equal(secretsMatch("abc", "abc123"), false);
  assert.equal(secretsMatch("abc123", "abc"), false);
});
check("behaviour: empty, missing and non-string fail", () => {
  for (const bad of ["", undefined, null, 123, {}, [], ["abc123"], true]) assert.equal(secretsMatch(bad, "abc123"), false, String(bad));
  assert.equal(secretsMatch("", ""), false);
  assert.equal(secretsMatch("abc123", ""), false);
  assert.equal(secretsMatch("abc123", undefined), false);
});
check("behaviour: token mode", () => {
  assert.equal(decideGatewayAuth(token, { authorization: "Bearer correct-horse-battery" }).allowed, true);
  assert.equal(decideGatewayAuth(token, { "x-mindstone-token": "correct-horse-battery" }).allowed, true);
  assert.equal(decideGatewayAuth(token, { authorization: "Bearer correct-horse-batterz" }).allowed, false);
  assert.equal(decideGatewayAuth(token, { authorization: "Bearer correct-horse" }).allowed, false);
  assert.equal(decideGatewayAuth(token, {}).allowed, false);
  assert.equal(decideGatewayAuth(token, { "x-mindstone-token": "" }).allowed, false);
  assert.equal(decideGatewayAuth(token, { "x-mindstone-token": [] }).allowed, false);
});
check("behaviour: password mode", () => {
  const basic = (p) => ({ authorization: `Basic ${Buffer.from(`user:${p}`).toString("base64")}` });
  assert.equal(decideGatewayAuth(password, basic("pw-correct-horse")).allowed, true);
  assert.equal(decideGatewayAuth(password, basic("pw-correct-horsf")).allowed, false);
  assert.equal(decideGatewayAuth(password, basic("pw")).allowed, false);
  assert.equal(decideGatewayAuth(password, basic("")).allowed, false);
  assert.equal(decideGatewayAuth(password, {}).allowed, false);
});

const source = readFileSync("packages/mindstone-core/src/security/gateway-auth.ts", "utf8");
const helper = source.slice(source.indexOf("export function secretsMatch"), source.indexOf("export function decideGatewayAuth"));
check("structure: helper hashes both values and calls timingSafeEqual on the digests", () => {
  assert.match(helper, /timingSafeEqual\(presentedDigest, expectedDigest\)/);
  assert.equal((helper.match(/createHash\("sha256"\)/g) ?? []).length, 2);
  assert.doesNotMatch(helper, /presented\s*[!=]==?\s*expected|expected\s*[!=]==?\s*presented/);
});
const decide = source.slice(source.indexOf("export function decideGatewayAuth"));
check("structure: decideGatewayAuth compares through secretsMatch, never with ===", () => {
  assert.match(decide, /secretsMatch\(suppliedToken, requirement\.token\)/);
  assert.match(decide, /secretsMatch\(suppliedPassword, requirement\.password\)/);
  assert.doesNotMatch(decide, /[!=]==?\s*requirement\.(token|password)|requirement\.(token|password)\s*[!=]==?/);
});
console.log("PASS: gateway auth comparison");
NODE
