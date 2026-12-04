#!/usr/bin/env bash
# The credential masker (core memory/redact.ts) runs on the gateway's event
# loop over chat text before it is indexed for recall, so it must stay linear
# in the length of the text and mask each documented shape whole.
#   - every pattern is timed on long adversarial text built from its own prefix
#   - keys with "-" and "_" in the body are masked whole, with no tail left
#   - ordinary text is left as it is
# Binds no port. Synthetic secrets only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
npx tsc -b packages/mindstone-core >/dev/null
node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { redactSecrets, REDACTED_SECRET } from "./packages/mindstone-core/dist/memory/redact.js";

// 1. Each shape is masked whole: no part of the sentinel survives.
const whole = [
  ["an sk- key", "sk-" + "A1b2C3d4".repeat(4)],
  ["an sk- key with hyphenated segments and an underscore", "sk-ant-api03-Qx7_SENTfake-TAILSENTINELabc-MORETAILSENT_1111AA"],
  ["a short-segment sk- key", "sk-ab_c-TAILSENTINELshort-x_y-z"],
  ["a Stripe live key", "sk_live_" + "SENT0123456789abcdef"],
  ["a Stripe restricted key", "rk_live_" + "SENT0123456789abcdef"],
  ["a Slack token", "xoxb-" + "123456789012-SENTabcdef"],
  ["a GitHub token", "ghp_" + "SENT0123456789abcdefghij"],
  ["a GitHub fine-grained token", "github_pat_" + "SENT0123456789_abcdefghij"],
  ["a GitLab token", "glpat-" + "SENT0123456789_abcdef-x"],
  ["an npm token", "npm_" + "SENT".repeat(9)],
  ["an AWS access key id", "AKIA" + "SENT0123456789AB"],
  ["an AWS temporary key id", "ASIA" + "SENT0123456789AB"],
  ["a Google API key", "AIza" + "SENT".repeat(8) + "abc"],
  ["a JWT", "eyJ" + "SENTheader01" + "." + "SENTpayload0123" + "." + "SENTsignature01"],
  ["a PEM private key", "-----BEGIN RSA PRIVATE KEY-----\nSENTbody\nSENTmore\n-----END RSA PRIVATE KEY-----"],
  ["a PGP private key block", "-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nSENTbody\n-----END PGP PRIVATE KEY BLOCK-----"],
  ["a private key with no END line", "-----BEGIN PRIVATE KEY-----\nSENTbody\nSENTmore"],
];
for (const [label, secret] of whole) {
  const out = redactSecrets(`before ${secret} after`);
  assert.ok(secret.includes("SENT") || secret.startsWith("sk-A1"), `${label}: the fixture has no sentinel`);
  assert.equal(out, `before ${REDACTED_SECRET}${label.includes("no END") ? "" : " after"}`, `${label}: ${out}`);
}

// 2. Ordinary text is left alone.
for (const plain of [
  "The task-list sk-ip is short.",
  "risk-based review of the desk-top setup",
  "eyJ is how a base64 JSON object starts.",
  "AKIA is a prefix; AKIA1234 is too short.",
  "npm_config_registry is a variable name",
  "Meeting notes: ship the release on Friday.",
]) assert.equal(redactSecrets(plain), plain, `changed ordinary text: ${plain}`);

// 3. Linear time: 264 KiB of text built from each pattern's own prefix and
// the characters its quantifier takes. The old sk- and JWT patterns took tens
// of seconds here; a second is a wide margin on a slow machine.
const SIZE = 264 * 1024;
const fill = (unit) => unit.repeat(Math.ceil(SIZE / unit.length)).slice(0, SIZE);
const hostile = {
  "sk- repeated": fill("sk-"),
  "sk- with short segments": fill("sk-a-"),
  "eyJ- repeated": fill("eyJ-"),
  "-eyJ repeated": fill("-eyJ"),
  "eyJ with dots": fill("eyJaaaaaaaaaa."),
  "one long token run": "eyJ" + "a".repeat(SIZE),
  "xoxb- repeated": fill("xoxb-"),
  "ghp_ repeated": fill("ghp_"),
  "github_pat_ repeated": fill("github_pat_"),
  "glpat- repeated": fill("glpat-"),
  "npm_ repeated": fill("npm_"),
  "sk_live_ repeated": fill("sk_live_"),
  "AKIA repeated": fill("AKIA"),
  "AIza repeated": fill("AIza"),
  "BEGIN lines with no END": fill("-----BEGIN PRIVATE KEY-----\n"),
  "BEGIN with a long label": fill("-----BEGIN " + "A ".repeat(30)),
  "END lines only": fill("-----END PRIVATE KEY-----\n"),
};
for (const [label, text] of Object.entries(hostile)) {
  const started = performance.now();
  redactSecrets(text);
  const ms = performance.now() - started;
  assert.ok(ms < 1000, `${label}: ${Math.round(ms)} ms on ${SIZE} characters`);
}
console.log("redact assertions passed");
NODE
echo "Redact smoke test passed."
