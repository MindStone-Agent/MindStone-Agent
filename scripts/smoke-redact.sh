#!/usr/bin/env bash
# The credential masker (core memory/redact.ts) runs on the gateway's event
# loop over chat text before it is indexed for recall, so it must stay linear
# in the length of the text and mask each documented shape whole.
#   - every pattern is timed on long adversarial text built from its own prefix
#   - keys with "-" and "_" in the body are masked whole, with no tail left
#   - ordinary text is left as it is
#   - the classification detectors (#324) are timed the same way
# Binds no port. Synthetic secrets only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
npx tsc -b packages/mindstone-core >/dev/null
node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { redactSecrets, REDACTED_SECRET } from "./packages/mindstone-core/dist/memory/redact.js";
import { detectClassified } from "./packages/mindstone-core/dist/classification/detectors.js";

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
  ["a GitLab token with a dotted suffix", "glpat-" + "SENT0123456789_abcdef-xyz01" + ".01.0z4gasmyq"],
  ["an sk- key with a project segment", "sk-proj-" + "SENTab-cd_ef-gh_ij-kl"],
  ["a Slack user token", "xoxp-" + "123456789012-SENTabcdef"],
  ["a GitHub OAuth token", "gho_" + "SENT0123456789abcdefghij"],
  ["a GitHub server token", "ghs_" + "SENT0123456789abcdefghij"],
  ["a Google API key that ends in a hyphen", "AIza" + "SENT".repeat(8) + "ab-"],
  ["an AWS access key id before an underscore", "AKIA" + "SENT0123456789AB", "_backup"],
  ["an npm token", "npm_" + "SENT".repeat(9)],
  ["an AWS access key id", "AKIA" + "SENT0123456789AB"],
  ["an AWS temporary key id", "ASIA" + "SENT0123456789AB"],
  ["a Google API key", "AIza" + "SENT".repeat(8) + "abc"],
  ["a JWT", "eyJ" + "SENTheader01" + "." + "SENTpayload0123" + "." + "SENTsignature01"],
  ["a PEM private key", "-----BEGIN RSA PRIVATE KEY-----\nSENTbody\nSENTmore\n-----END RSA PRIVATE KEY-----"],
  ["a PGP private key block", "-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nSENTbody\n-----END PGP PRIVATE KEY BLOCK-----"],
  ["a private key with no END line", "-----BEGIN PRIVATE KEY-----\nSENTbody\nSENTmore"],
];
for (const [label, secret, tail = ""] of whole) {
  // In a sentence, in quotes, and as a query value: the key is masked whole each time.
  const out = redactSecrets(`before ${secret}${tail} after`);
  assert.equal(out, `before ${REDACTED_SECRET}${tail}${label.includes("no END") ? "" : " after"}`, `${label}: ${out}`);
  if (secret.includes("\n")) continue;
  assert.equal(redactSecrets(`"${secret}"`), `"${REDACTED_SECRET}"`, `${label} in quotes`);
  assert.equal(redactSecrets(`?key=${secret}&a=1`), `?key=${REDACTED_SECRET}&a=1`, `${label} in a query`);
  assert.equal(redactSecrets(secret), REDACTED_SECRET, `${label} alone`);
}

// 2. Ordinary text is left alone.
for (const plain of [
  "The task-list sk-ip is short.",
  "risk-based review of the desk-top setup",
  "eyJ is how a base64 JSON object starts.",
  "AKIA is a prefix; AKIA1234 is too short.",
  "npm_config_registry is a variable name",
  "Meeting notes: ship the release on Friday.",
  "sk-learn-pipeline-configuration-v2",
  ".sk-chasing-dots-container and sk-spinner-wandering-cubes",
  "branch sk-fix-login-redirect-loop, file sk-2024-11-quarterly-report-final.pdf",
  "https://example.sk/sk-produkty-a-sluzby-pre-firmy",
  "sk-abcdefghijklmno is one character short",
  "npm_lifecycleeventnameforthisscriptrunnerprocess01",
  "npm_package_dependencies_typescript_version_number_x",
  "#ASIANDEVELOPMENTBANK and ASIAPACIFICECONOMICS",
  "xoxz-0123456789ab is not a Slack prefix",
  "ghx_0123456789abcdefghijkl is not a GitHub prefix",
]) assert.equal(redactSecrets(plain), plain, `changed ordinary text: ${plain}`);

// 3. Linear time: 264 KiB of text built from each pattern's own prefix and
// the characters its quantifier takes. The old sk- and JWT patterns took tens
// of seconds here; a second is a wide margin on a slow machine.
const SIZE = 264 * 1024;
const fill = (unit) => unit.repeat(Math.ceil(SIZE / unit.length)).slice(0, SIZE);
const hostile = {
  "sk- repeated": fill("sk-"),
  "sk- with short segments": fill("sk-a-"),
  "sk- then fifteen characters": fill("sk-aaaaaaaaaaaaaaa."),
  "sk-proj- repeated": fill("sk-proj-"),
  "ASIA with no digit": fill("ASIAAAAAAAAAAAAAAAAA "),
  "glpat- with dots": fill("glpat-aaaaaaaaaaaaaaaaaaaa.a."),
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

// 4. The classification detectors (core classification/detectors.ts, #324) run inline on prompts,
// tool results and uploads, so they keep the same rule: every one of them, on the hostile text
// above (credential reuses these patterns) and on text built from each detector's own shape.
const detectorHostile = {
  ...hostile,
  "digit groups of one": fill("1 "),
  "digit groups split by hyphens": fill("4-"),
  "card-length groups": fill("4111 1111 1111 1111 "),
  "card groups glued to a letter": fill("4111 1111 1111 1111x "),
  "one long digit run": "4".repeat(SIZE),
  "digit runs glued to a letter": fill("1".repeat(24) + "x "),
  "digit groups glued to a letter": fill("1111 1111 1111 1111 1111 1111x "),
  "Luhn-valid cards back to back": fill("4111111111111111 "),
  "SSN prefix repeated": fill("536-90-"),
  "SSN-shaped chain": fill("536-90-4399-"),
  "IBAN starts repeated": fill("DE89"),
  "IBAN starts with spaces": fill("DE89 "),
  "IBAN groups repeated": fill("DE89 3704 "),
  "lower-case IBAN starts": fill("gb82 west "),
  "unknown country starts": fill("ZZ12 3456 "),
  "a near-IBAN repeated": fill("DE8937040044053201300 "),
  "digit groups split by dots": fill("4."),
  "digit groups split by no-break spaces": fill("4\u00a0"),
  "IBAN groups split by no-break spaces": fill("DE89\u00a03704\u00a0"),
};
for (const [label, text] of Object.entries(detectorHostile)) {
  const started = performance.now();
  detectClassified(text);
  const ms = performance.now() - started;
  assert.ok(ms < 1000, `detectClassified, ${label}: ${Math.round(ms)} ms on ${text.length} characters`);
}
console.log("classification detector timing passed");
NODE
echo "Redact smoke test passed."
