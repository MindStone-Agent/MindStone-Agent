#!/usr/bin/env bash
# Data classification, PR 1 (#324): the policy core in packages/mindstone-core/src/classification.
#   - level ordering, config validation, the monotone level → models view
#   - the clearance matcher: first match, unmatched → top level (fail-open, D5), a catch-all restricts
#   - decide(): each outcome (allow, route, redact, refuse, approval), and off changes nothing
#   - tickets can't be forged: a type test (tsc) and a runtime test (the WeakSet)
#   - detectors: true and false positives (their linear-time timing is in scripts/smoke-redact.sh)
#   - doctor: no lines without the block; classification.fail_open lists the safety caps
# Binds no port. Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
npx tsc -b packages/mindstone-core >/dev/null
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. The type half of the ticket check: a PolicyTicket can't be written without a cast. Each
# @ts-expect-error must be used, so a ticket type that a literal satisfies fails this compile.
mkdir -p "$TMP_DIR/types"
cat > "$TMP_DIR/types/forge.ts" <<TS
import type { PolicyTicket, PolicyDecision } from "${PROJECT_ROOT}/packages/mindstone-core/dist/classification/index.js";
// @ts-expect-error a ticket literal is not a PolicyTicket: the brand can't be written
const forged: PolicyTicket = { destination: { kind: "model", id: "openai/gpt-5" }, level: "restricted", flow: "model_call" };
// @ts-expect-error nor can an allow decision be built around one
const decision: PolicyDecision = { outcome: "allow", ticket: { destination: { kind: "model", id: "x" }, level: "public", flow: "model_call" } };
declare const minted: PolicyTicket;
// @ts-expect-error a minted ticket's destination is read-only
minted.destination = { kind: "model", id: "other" };
// @ts-expect-error a minted ticket's level is read-only
minted.level = "restricted";
// A real ticket passes where one is required.
function send(ticket: PolicyTicket): string { return ticket.destination.id; }
send(minted);
export { forged, decision };
TS
cat > "$TMP_DIR/types/tsconfig.json" <<JSON
{ "compilerOptions": { "strict": true, "noEmit": true, "module": "NodeNext", "moduleResolution": "NodeNext", "target": "ES2022", "skipLibCheck": true }, "files": ["forge.ts"] }
JSON
npx tsc -p "$TMP_DIR/types/tsconfig.json"
echo "ticket type test passed"

MINDSTONE_ROOT="$PROJECT_ROOT" node --input-type=module <<'NODE'
import assert from "node:assert/strict";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/classification/index.js`);
const {
  resolveClassificationPolicy, levelOrder, levelRank, compareLevels, maxLevel, DEFAULT_CLASSIFICATION_LEVELS,
  matchClearance, clearanceTable, classificationFailsOpen, decide, isPolicyTicket, verifyPolicyTicket,
  detectClassified, detectedLevel, maskDetectorHits, policyDetectorOptions, classificationDoctorChecks,
} = core;
let count = 0;
const ok = (value, message) => { assert.ok(value, message); count += 1; };
const eq = (a, b, message) => { assert.deepEqual(a, b, message); count += 1; };
const policyOf = (raw) => {
  const resolved = resolveClassificationPolicy(raw);
  assert.ok(resolved.ok, `expected a valid policy: ${resolved.errors.join("; ")}`);
  return resolved.policy;
};
const errorsOf = (raw) => {
  const resolved = resolveClassificationPolicy(raw);
  assert.equal(resolved.ok, false, `expected errors for ${JSON.stringify(raw)}`);
  return resolved.errors.join("\n");
};
const request = (level, destination, labels = [{ level, by: "detector", reasons: ["credential"] }], flow = "model_call") => ({
  flow, destination, level, labels,
  actor: { audience: "owner", userId: "u1", agentId: "default", sessionKey: "agent:default:main", delegateChild: false },
  purpose: "chat_reply",
});
const model = (id) => ({ kind: "model", id });

// --- Levels: the array order is the ordering. ---
{
  const order = levelOrder(DEFAULT_CLASSIFICATION_LEVELS);
  eq(order.levels.map((l) => l.id), ["public", "internal", "confidential", "restricted"], "default levels, lowest first");
  eq([order.bottom, order.top], ["public", "restricted"], "bottom and top");
  ok(compareLevels(order, "restricted", "confidential") > 0, "restricted outranks confidential");
  ok(compareLevels(order, "public", "internal") < 0, "public is below internal");
  eq(compareLevels(order, "internal", "internal"), 0, "a level equals itself");
  eq(levelRank(order, "no-such-level"), 3, "an unknown label ranks as the top level, never as unlabelled");
  eq(maxLevel(order, ["internal", "confidential"], "public"), "confidential", "max of labels");
  eq(maxLevel(order, [], "public"), "public", "no labels: the floor");
  const custom = policyOf({ levels: [{ id: "unclass", name: "Unclassified" }, { id: "secret", name: "Secret" }, { id: "ts", name: "Top Secret" }], detectors: { credential: { level: "ts" }, payment_card: { level: "secret" }, us_ssn: { level: "secret" }, iban: { level: "secret" } }, memory: { maxLevel: "secret" }, events: { excerptMaxLevel: "secret" } });
  eq([custom.order.bottom, custom.order.top, custom.defaultLevel], ["unclass", "ts", "unclass"], "a renamed scheme orders by its array, default is its lowest");
}

// --- Config: defaults are fail-open (D5) and off. ---
{
  const policy = policyOf(undefined);
  eq(policy.enabled, false, "off by default");
  eq([policy.defaultLevel, policy.injectLevel, policy.hostLevel, policy.legacyLevel], ["public", "public", "public", "public"], "unlabelled content is Public, and inject/host/legacy follow it");
  eq(policy.clearance.length, 0, "no clearance rules by default");
  eq(policy.memoryMaxLevel, "confidential", "memory.maxLevel defaults to confidential");
  eq(Object.values(policy.detectors).every((d) => d.enabled && d.toolOutput === "mask"), true, "every detector on, masking in tool output");
  eq([policy.detectors.credential.level, policy.detectors.payment_card.level, policy.detectors.us_ssn.level, policy.detectors.iban.level], ["restricted", "confidential", "confidential", "confidential"], "the §2.5 default levels");
  ok(Object.isFrozen(policy) && Object.isFrozen(policy.clearance) && Object.isFrozen(policy.detectors), "the policy is frozen");
  eq(policyOf({ enabled: true, defaultLevel: "internal" }).hostLevel, "internal", "host level follows defaultLevel");

  // Validation (§1.1, §4.1, §4.2, §4.4).
  ok(/used by an earlier level/.test(errorsOf({ levels: [{ id: "a", name: "A" }, { id: "a", name: "B" }] })), "duplicate level ids");
  ok(/2 to 8 levels/.test(errorsOf({ levels: [{ id: "a", name: "A" }] })), "one level is too few");
  ok(/2 to 8 levels/.test(errorsOf({ levels: Array.from({ length: 9 }, (_, i) => ({ id: `l${i}`, name: `L${i}` })) })), "nine levels are too many");
  ok(/defaultLevel must name a level/.test(errorsOf({ defaultLevel: "secret" })), "defaultLevel must name a level");
  ok(/clearance\[0\]\.level must name a level/.test(errorsOf({ models: { clearance: [{ match: "ollama/*", level: "top" }] } })), "a rule must name a level");
  ok(/never reached/.test(errorsOf({ models: { clearance: [{ match: "*", level: "public" }, { match: "ollama/*", level: "restricted" }] } })), "a rule after the catch-all is shadowed");
  ok(/never reached/.test(errorsOf({ models: { clearance: [{ match: "ollama/*", level: "public" }, { match: "ollama/qwen3:32b", level: "restricted" }] } })), "a specific rule after its wildcard is shadowed");
  ok(/never reached/.test(errorsOf({ models: { clearance: [{ match: "ollama/qwen3", level: "public" }, { match: "ollama/qwen3", level: "internal" }] } })), "a duplicate rule is shadowed");
  ok(/cleared only for public/.test(errorsOf({ models: { clearance: [{ match: "*", level: "public" }] }, outcomes: { internal: { uncleared: "route", routeTo: "openai/gpt-5" } } })), "routeTo must be cleared for its level");
  ok(/no model is cleared for restricted/.test(errorsOf({ models: { clearance: [{ match: "ollama/*", level: "confidential" }, { match: "*", level: "public" }] }, outcomes: { restricted: { uncleared: "approval" } } })), "approval can't apply to a level no model is cleared for");
  ok(/no model is cleared for restricted/.test(errorsOf({ models: { clearance: [{ match: "embedding:ollama/*", level: "restricted" }, { match: "*", level: "public" }] }, outcomes: { restricted: { uncleared: "refuse", else: "approval" } } })), "an embedder rule doesn't count as a cleared model");
  ok(/no model is cleared for restricted/.test(errorsOf({ models: { clearance: [{ match: "*/*", level: "public" }] }, outcomes: { restricted: { uncleared: "approval" } } })), "a */* catch-all counts: approval can't apply (review S2)");
  ok(/at most 200/.test(errorsOf({ models: { clearance: Array.from({ length: 201 }, (_, i) => ({ match: `p${i}/m`, level: "public" })) } })), "the rule count is capped");
  ok(/already covers "email"/.test(errorsOf({ zones: [{ id: "a", kind: "connector", target: "email", level: "internal", maxLevel: "internal" }, { id: "b", kind: "connector", target: "email", level: "internal", maxLevel: "restricted" }] })), "two ceilings for one connector are refused");
  ok(!/must name a level/.test(errorsOf({ levels: [{ id: "a", name: "A" }, { id: "B!", name: "B" }], defaultLevel: "a" })), "a broken level set stops before cascading level errors");
  ok(/not a detector/.test(errorsOf({ detectors: { passport: {} } })), "unknown detector category");
  ok(/payment_card\.level must be set/.test(errorsOf({ levels: [{ id: "low", name: "Low" }, { id: "high", name: "High" }] })), "a level set without the default detector level must name one");
  ok(/maxLevel must name a level/.test(errorsOf({ zones: [{ id: "email", kind: "connector", target: "email", level: "confidential", maxLevel: "nope" }] })), "a zone ceiling must name a level");
  ok(/target must name/.test(errorsOf({ zones: [{ id: "kb", kind: "kb", level: "internal" }] })), "a kb zone needs a target");
  ok(/must be true or false/.test(errorsOf({ enabled: "yes" })), "enabled must be a boolean");
  ok(/must be an object/.test(errorsOf("on")), "the block must be an object");
  const typo = resolveClassificationPolicy({ enabled: false, defaultlevel: "restricted" });
  ok(typo.ok && /defaultlevel is not a known setting/.test(typo.warnings.join()), "an unknown key is warned about, not silently used");
}

// --- The model table: first match, monotone, fail-open, catch-all. ---
const restrictedInstall = {
  enabled: true,
  models: { clearance: [
    { match: "ollama/*", level: "restricted" },
    { match: "azure-foundry/gpt-4.1", level: "internal" },
    { match: "azure-foundry/*", level: "confidential" },
    { match: "embedding:ollama:*", level: "restricted" },
    { match: "embedding:openai:*", level: "internal" },
    { match: "*", level: "public" },
  ] },
  outcomes: {
    internal: { uncleared: "route", routeTo: ["azure-foundry/gpt-4.1", "ollama/qwen3:32b"] },
    confidential: { uncleared: "route", routeTo: "ollama/qwen3:32b", else: "refuse" },
    restricted: { uncleared: "approval", else: "refuse" },
  },
};
{
  const policy = policyOf(restrictedInstall);
  const order = policy.order;
  const clearanceOf = (id) => matchClearance(order, policy.clearance, id);
  eq(clearanceOf("ollama/qwen3:32b").level, "restricted", "first match: ollama");
  eq(clearanceOf("azure-foundry/gpt-4.1").level, "internal", "first match: the specific azure rule wins over the later wildcard");
  eq(clearanceOf("azure-foundry/gpt-5").level, "confidential", "first match: other azure models take the wildcard");
  eq(clearanceOf("openai/gpt-5"), { level: "public", ruleIndex: 5, ruleId: "models.clearance[5]" }, "the catch-all restricts an unlisted model");
  eq(clearanceOf("embedding:openai:text-embedding-3-small").level, "internal", "embedders match embedding:<spec>");
  eq(clearanceOf("Ollama/qwen3").level, "public", "matching is case-sensitive: a differently cased id falls to the catch-all");
  eq(clearanceOf("ollama/" + "a".repeat(600)).level, "public", "an over-long id takes the catch-all");
  const noCatch = policyOf({ enabled: true, models: { clearance: [{ match: "ollama/*", level: "restricted" }] } });
  eq(matchClearance(noCatch.order, noCatch.clearance, "ollama/" + "a".repeat(600)).level, "public", "an over-long id with rules but no catch-all is cleared for the lowest level only");
  eq(matchClearance(noCatch.order, [], "x/" + "a".repeat(600)).level, "restricted", "no rules (fail-open): an over-long id is still cleared for everything");
  eq(matchClearance(noCatch.order, [{ match: "*/*", level: "internal" }], "x/" + "a".repeat(600)).level, "internal", "an over-long id takes a */* catch-all's level");
  ok(clearanceTable(noCatch.order, [{ match: "*/*", level: "public" }]).every((row) => !row.unmatched), "a */* catch-all leaves no model unmatched in the table");
  const slashCatch = policyOf({ enabled: true, models: { clearance: [{ match: "*/*", level: "public" }] }, outcomes: { restricted: { uncleared: "refuse" } } });
  eq(decide(request("restricted", model("openai/gpt-5")), { ...slashCatch, outcomes: { restricted: { uncleared: "approval", routeTo: [], else: "refuse" } } }).outcome, "refuse", "decide: a */* catch-all leaves no model for approval");
  ok(!classificationFailsOpen(policy), "a rule below the top level means it no longer fails open");

  // Monotone: whatever is allowed at a level is allowed at every level below it.
  const table = clearanceTable(order, policy.clearance);
  eq(table.map((row) => row.level), ["public", "internal", "confidential", "restricted"], "one row per level");
  for (let i = 1; i < table.length; i += 1) {
    for (const pattern of table[i].patterns) ok(table[i - 1].patterns.includes(pattern), `monotone: ${pattern} at ${table[i].level} is also at ${table[i - 1].level}`);
  }
  eq(table[3].patterns, ["ollama/*", "embedding:ollama:*"], "restricted: only the local models");
  eq(table[0].patterns.length, 6, "public: every rule");
  eq(table.every((row) => row.unmatched === false), true, "with a catch-all, nothing is unmatched");

  // Fail-open (D5): with no catch-all, an unmatched model gets the top level.
  const open = policyOf({ enabled: true, models: { clearance: [{ match: "azure-foundry/*", level: "confidential" }] } });
  eq(matchClearance(open.order, open.clearance, "openai/gpt-5"), { level: "restricted", ruleId: "unmatched" }, "unmatched → top level");
  eq(decide(request("restricted", model("openai/gpt-5")), open).outcome, "allow", "fail-open: an unmatched model may see Restricted");
  eq(decide(request("restricted", model("azure-foundry/gpt-5")), open).outcome, "refuse", "the restricted pattern is enforced");
  ok(clearanceTable(open.order, open.clearance).every((row) => row.unmatched), "without a catch-all, unmatched models are cleared at every level");
  ok(classificationFailsOpen(policyOf({ enabled: true })), "no rules: fails open");
  ok(classificationFailsOpen(policyOf({ enabled: true, models: { clearance: [{ match: "*", level: "restricted" }] } })), "rules only at the top level: still fails open");
  ok(!classificationFailsOpen(policyOf({ enabled: true, models: { clearance: [{ match: "*", level: "public" }] } })), "a catch-all at public: fail-closed");
}

// --- decide(): each outcome. ---
{
  const policy = policyOf(restrictedInstall);
  const allow = decide(request("public", model("openai/gpt-5")), policy);
  eq(allow.outcome, "allow", "allow: public content to a public model");
  eq([allow.ticket.destination.id, allow.ticket.level], ["openai/gpt-5", "public"], "allow: the ticket is bound to the destination and level");

  const routed = decide(request("internal", model("openai/gpt-5")), policy);
  eq([routed.outcome, routed.to, routed.ticket.destination.id], ["route", "azure-foundry/gpt-4.1", "azure-foundry/gpt-4.1"], "route: the first routeTo cleared for the level, ticket for the target");
  eq(routed.notice.code, "routed", "route: a routed notice");
  ok(/Internal/.test(routed.notice.text) && /gpt-4\.1 answered/.test(routed.notice.text), "route notice names the level and the model that answered");
  const routedConfidential = decide(request("confidential", model("azure-foundry/gpt-4.1")), policy);
  eq([routedConfidential.outcome, routedConfidential.to], ["route", "ollama/qwen3:32b"], "route: confidential goes to the local model");
  eq(decide(request("confidential", { kind: "tool", id: "web-search" }), policyOf({ ...restrictedInstall, zones: [{ id: "web", kind: "mcp_server", target: "web-search", level: "public", maxLevel: "public" }] })).outcome, "refuse", "route doesn't apply to a tool: its else (refuse) does");

  const approval = decide(request("restricted", model("azure-foundry/gpt-5")), policy);
  eq(approval.outcome, "approval", "approval: restricted to an uncleared model");
  eq(approval.proposal, { level: "restricted", reasons: ["credential"], destination: { kind: "model", id: "azure-foundry/gpt-5" }, userId: "u1", agentId: "default", sessionKey: "agent:default:main" }, "approval: the proposal holds no content");
  ok(!("ticket" in approval), "approval: no ticket");

  const refusing = policyOf({ enabled: true, models: { clearance: [{ match: "ollama/*", level: "restricted" }, { match: "*", level: "public" }] } });
  const refused = decide(request("confidential", model("openai/gpt-5"), [{ level: "confidential", by: "detector", reasons: ["payment_card"] }]), refusing);
  eq(refused.outcome, "refuse", "refuse: the default for a level with no outcome");
  ok(!("ticket" in refused), "refuse: no ticket");
  ok(/payment card number \(Confidential\)/.test(refused.notice.text) && /Edit the message/.test(refused.notice.text), "refuse notice names the reason and level and the way out");

  const redacting = policyOf({ enabled: true, models: { clearance: [{ match: "*", level: "internal" }] }, outcomes: { restricted: { uncleared: "redact" }, confidential: { uncleared: "redact" } } });
  const labels = [
    { level: "public", by: "default" },
    { level: "restricted", by: "zone", zone: "hr" },
    { level: "internal", by: "user" },
    { level: "confidential", by: "detector", reasons: ["iban"] },
  ];
  const redacted = decide(request("restricted", model("openai/gpt-5"), labels), redacting);
  eq(redacted.outcome, "redact", "redact: above-clearance labels are left out");
  eq(redacted.drop, [{ label: 1, level: "restricted" }, { label: 3, level: "confidential" }], "redact: exactly the labels above the model's clearance");
  eq(redacted.ticket.level, "internal", "redact: the ticket covers only what's left, the model's clearance");
  eq(decide(request("restricted", model("openai/gpt-5"), []), redacting).outcome, "refuse", "redact with no labelled item to drop refuses");
  eq(decide(request("restricted", model("openai/gpt-5"), [{ level: "confidential", by: "detector", reasons: ["iban"] }]), redacting).outcome, "refuse", "redact refuses when the labels don't account for the whole level (review S3)");

  eq(decide(request("ultra-secret", model("ollama/qwen3")), policy).outcome, "allow", "an unknown level is the top level: a restricted-cleared model may take it");
  eq(decide(request("ultra-secret", model("openai/gpt-5")), refusing).outcome, "refuse", "an unknown level is the top level: a public model may not");
  eq(decide(request("confidential", { kind: "embedder", id: "openai:text-embedding-3-small" }, [], "embed"), policy).outcome, "refuse", "embedders are checked as embedding:<spec>");
  eq(decide(request("confidential", { kind: "embedder", id: "ollama:nomic-embed-text" }, [], "embed"), policy).outcome, "allow", "a local embedder is cleared");
  eq(decide(request("restricted", { kind: "memory", id: "learned" }, [], "memory_write"), policyOf({ enabled: true })).outcome, "refuse", "memory above memory.maxLevel is refused even under fail-open");
  eq(decide(request("confidential", { kind: "connector", id: "email" }, [], "tool_egress"), policyOf({ enabled: true })).outcome, "allow", "a connector with no ceiling is not restricted (fail-open)");
  eq(decide(request("confidential", { kind: "connector", id: "email" }, [], "tool_egress"), policyOf({ enabled: true, zones: [{ id: "email", kind: "connector", target: "email", level: "internal", maxLevel: "internal" }] })).outcome, "refuse", "a connector's maxLevel is its ceiling");

  // Defence in depth: approval for a level no model can be cleared for refuses, even in a policy
  // that skipped validation.
  const noRestricted = policyOf({ enabled: true, models: { clearance: [{ match: "ollama/*", level: "confidential" }, { match: "*", level: "public" }] } });
  const forgedPolicy = { ...noRestricted, outcomes: { restricted: { uncleared: "approval", routeTo: [], else: "refuse" } } };
  eq(decide(request("restricted", model("openai/gpt-5")), forgedPolicy).outcome, "refuse", "approval never grants a level with no cleared model");

  // Off changes nothing: every request is allowed, with a ticket, whatever the rules say.
  const off = policyOf({ ...restrictedInstall, enabled: false });
  for (const level of ["public", "internal", "confidential", "restricted", "unknown"]) {
    const decision = decide(request(level, model("openai/gpt-5")), off);
    eq(decision.outcome, "allow", `off: ${level} is allowed`);
    ok(isPolicyTicket(decision.ticket), `off: ${level} still gets a real ticket`);
  }
  ok(decide(request("public", model("openai/gpt-5")), policy).ticket !== decide(request("public", model("openai/gpt-5")), policy).ticket, "each decision mints its own ticket");
}

// --- Tickets can't be forged at runtime (§3.1). ---
{
  const policy = policyOf(restrictedInstall);
  const { ticket } = decide(request("confidential", model("ollama/qwen3:32b")), policy);
  const destination = model("ollama/qwen3:32b");
  ok(isPolicyTicket(ticket), "a minted ticket is recognised");
  eq(verifyPolicyTicket(ticket, { destination, level: "confidential" }, policy), { ok: true }, "a minted ticket passes for its destination and level");
  eq(verifyPolicyTicket(ticket, { destination, level: "internal" }, policy), { ok: true }, "and for a lower level");
  const forgeries = {
    "a literal": { destination, level: "restricted", flow: "model_call" },
    "a spread copy": { ...ticket },
    "a structured clone": structuredClone(ticket),
    "a JSON round trip": JSON.parse(JSON.stringify(ticket)),
    "an object inheriting from a ticket": Object.create(ticket),
    "a Proxy of a ticket": new Proxy(ticket, {}),
    "null": null,
    "a string": "ticket",
  };
  for (const [label, forged] of Object.entries(forgeries)) {
    ok(!isPolicyTicket(forged), `${label} is not a ticket`);
    eq(verifyPolicyTicket(forged, { destination, level: "public" }, policy), { ok: false, reason: "not_minted" }, `${label} is refused`);
  }
  eq(verifyPolicyTicket(ticket, { destination: model("openai/gpt-5"), level: "public" }, policy), { ok: false, reason: "wrong_destination" }, "a ticket for one model doesn't cover another");
  eq(verifyPolicyTicket(ticket, { destination: { kind: "embedder", id: "ollama/qwen3:32b" }, level: "public" }, policy), { ok: false, reason: "wrong_destination" }, "nor another kind with the same id");
  eq(verifyPolicyTicket(ticket, { destination, level: "restricted" }, policy), { ok: false, reason: "level_too_high" }, "a ticket doesn't cover a higher level");
  eq(verifyPolicyTicket(ticket, { destination, level: "made-up" }, policy), { ok: false, reason: "level_too_high" }, "an unknown expected level counts as the top");
  assert.throws(() => { ticket.destination.id = "openai/gpt-5"; }, TypeError, "a ticket's destination can't be changed");
  assert.throws(() => { ticket.level = "restricted"; }, TypeError, "a ticket's level can't be changed");
  assert.throws(() => { ticket.destination = destination; }, TypeError, "a ticket's destination can't be replaced");
  count += 3;
  eq(verifyPolicyTicket(ticket, { destination, level: "confidential" }, policy), { ok: true }, "the ticket is unchanged after the attempts");
  const offPolicy = policyOf({ enabled: false });
  const offTicket = decide(request("restricted", destination), offPolicy).ticket;
  eq(verifyPolicyTicket(offTicket, { destination, level: "restricted" }, offPolicy), { ok: true }, "off: a ticket is checked for minting, policy and destination");
  eq(verifyPolicyTicket(offTicket, { destination, level: "public" }, policy), { ok: false, reason: "wrong_policy" }, "a ticket minted while off covers nothing once on (review S2)");
  const looseTicket = decide(request("restricted", model("azure-foundry/gpt-5")), policyOf({ enabled: true })).ticket;
  eq(verifyPolicyTicket(looseTicket, { destination: model("azure-foundry/gpt-5"), level: "restricted" }, policy), { ok: false, reason: "wrong_policy" }, "a ticket from a looser table doesn't survive a reload to a stricter one (review S2)");
  eq(verifyPolicyTicket(ticket, { destination, level: "confidential" }, policyOf(restrictedInstall)), { ok: false, reason: "wrong_policy" }, "an equal but separately resolved policy is another policy");
}

// --- Detectors: true positives, with exact spans. ---
{
  const spans = (text, options) => detectClassified(text, options).map((hit) => [hit.category, text.slice(hit.start, hit.end)]);
  const positives = [
    ["credential", "sk-ant-api03-Qx7_SENTfake-TAILSENTINELabc", "key sk-ant-api03-Qx7_SENTfake-TAILSENTINELabc here"],
    ["credential", "AKIA" + "SENT0123456789AB", "aws AKIA" + "SENT0123456789AB, ok"],
    ["credential", "eyJ" + "SENTheader01.SENTpayload0123.SENTsignature01", "jwt eyJ" + "SENTheader01.SENTpayload0123.SENTsignature01"],
    ["credential", "-----BEGIN RSA PRIVATE KEY-----\nSENT\n-----END RSA PRIVATE KEY-----", "x -----BEGIN RSA PRIVATE KEY-----\nSENT\n-----END RSA PRIVATE KEY----- y"],
    ["payment_card", "4111111111111111", "card 4111111111111111."],
    ["payment_card", "4111 1111 1111 1111", "Card: 4111 1111 1111 1111 exp 12/26"],
    ["payment_card", "4111-1111-1111-1111", "(4111-1111-1111-1111)"],
    ["payment_card", "4111 1111 1111 1111", "Card 4111 1111 1111 1111 12 26"],
    ["payment_card", "5555555555554444", "mc 5555555555554444"],
    ["payment_card", "2223003122003222", "mc2 2223003122003222"],
    ["payment_card", "3782 822463 10005", "amex 3782 822463 10005"],
    ["payment_card", "6011111111111117", "discover 6011111111111117"],
    ["payment_card", "3530111333300000", "jcb 3530111333300000"],
    ["payment_card", "30569309025904", "diners 30569309025904"],
    ["payment_card", "6200000000000005", "unionpay 6200000000000005"],
    ["us_ssn", "536-90-4399", "SSN 536-90-4399."],
    ["us_ssn", "536-90-4399", "ssn:536-90-4399"],
    ["iban", "DE89370400440532013000", "IBAN DE89370400440532013000"],
    ["iban", "DE89 3704 0044 0532 0130 00", "IBAN: DE89 3704 0044 0532 0130 00, thanks"],
    ["iban", "GB82WEST12345698765432", "gb GB82WEST12345698765432"],
    ["iban", "gb82 west 1234 5698 7654 32", "lower gb82 west 1234 5698 7654 32"],
    ["iban", "FR1420041010050500013M02606", "fr FR1420041010050500013M02606"],
    ["iban", "NL91ABNA0417164300", "nl NL91ABNA0417164300"],
    ["iban", "NO9386011117947", "no NO9386011117947"],
    ["iban", "DE89\u00a03704\u00a00044\u00a00532\u00a00130\u00a000", "nbsp DE89\u00a03704\u00a00044\u00a00532\u00a00130\u00a000"],
    ["payment_card", "4111\u00a01111\u00a01111\u00a01111", "nbsp 4111\u00a01111\u00a01111\u00a01111"],
    ["payment_card", "4111\t1111\t1111\t1111", "tab 4111\t1111\t1111\t1111"],
    ["payment_card", "2200000000000004", "mir 2200000000000004"],
    ["payment_card", "6500000000003", "maestro 65 13 digits 6500000000003"],
  ];
  for (const [category, expected, text] of positives) {
    ok(spans(text).some(([c, s]) => c === category && s === expected), `${category}: ${JSON.stringify(text)} → ${JSON.stringify(spans(text))}`);
  }
  // False positives: shapes that look close and are not.
  const negatives = [
    "4111111111111112",                 // fails Luhn
    "1234567890123452",                 // no issuer prefix
    "1733400000000",                     // a 13-digit epoch in milliseconds
    "978-0-306-40615-7",                // an ISBN
    "41111111111111111111",              // 20 digits in a row: not a card
    "x4111111111111111",                 // glued to a word
    "4111111111111111abc",               // glued to a word
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", // a hash
    "123e4567-e89b-12d3-a456-426614174000", // a UUID
    "+1 415 555 0123",                   // a phone number
    "4111.1111.1111.1111",               // dots are not a card separator (IPs, versions, prices)
    "4111 1111-1111 1111",               // mixed separators
    "41 11 11 11 11 11 11 11",           // not a card layout
    "Totals: 4111 111 1111 1111",        // a row of numbers: later groups fit, the layout does not
    "10.0.0.1 192.168.1.20 172.16.0.5 8.8.8.8",
    "deps: 1.2.3 4.5.6 7.8.9 10.11.12",
    "000-12-3456", "666-12-3456", "900-12-3456", "536-00-4399", "536-90-0000", // SSN ranges never issued
    "078-05-1120", "123-45-6789", "219-09-9999", // published example SSNs
    "1536-90-4399", "536-90-43990", "a536-90-4399", "536-90-4399-1", "555-123-4567", "2024-12-05",
    "DE89370400440532013001",           // bad IBAN check digits
    "DE8937040044053201300",            // one character short
    "DE89370400440532013000X",          // glued to a word
    "XX89370400440532013000",           // no such country
    "The task-list sk-ip is short. Meeting notes: ship on Friday.",
  ];
  for (const text of negatives) eq(spans(text), [], `no hit in ${JSON.stringify(text)}`);

  // Options and policy: a disabled category doesn't run; levels map per category.
  const mixed = "key AKIA" + "SENT0123456789AB card 4111111111111111 iban DE89370400440532013000 ssn 536-90-4399";
  eq(spans(mixed).map(([c]) => c), ["credential", "payment_card", "iban", "us_ssn"], "every category in one text, in order");
  eq(spans(mixed, { categories: { payment_card: false } }).map(([c]) => c), ["credential", "iban", "us_ssn"], "a disabled category doesn't run");
  const policy = policyOf({ enabled: true, detectors: { credential: { enabled: false } } });
  eq(spans(mixed, policyDetectorOptions(policy)).map(([c]) => c), ["payment_card", "iban", "us_ssn"], "the policy's detector switches apply");
  eq(detectedLevel(policyOf(undefined), detectClassified(mixed)), "restricted", "a credential raises to restricted");
  eq(detectedLevel(policyOf(undefined), detectClassified("card 4111111111111111")), "confidential", "a card raises to confidential");
  eq(detectedLevel(policyOf(undefined), detectClassified("nothing here")), undefined, "a clean scan raises nothing (and proves nothing)");
  eq(detectedLevel(policy, detectClassified("AKIA" + "SENT0123456789AB")), undefined, "a disabled category raises nothing");
  const masked = maskDetectorHits(mixed, detectClassified(mixed));
  eq(masked, "key [credential] card [payment card] iban [bank account number] ssn [social security number]", "masking replaces each span with its category");
  ok(!/SENT|4111|DE89|4399/.test(masked), "no detected text survives masking");
}

// --- Doctor checks (§4.1, §11 D5). ---
{
  eq(classificationDoctorChecks({ raw: undefined }), [], "no block: no doctor lines at all");
  const offChecks = classificationDoctorChecks({ raw: { enabled: false } });
  eq(offChecks.map((c) => [c.id, c.severity]), [["classification.enabled", "info"]], "configured but off: one info line");
  const failOpen = classificationDoctorChecks({ raw: { enabled: true }, agentModels: { default: "openai/gpt-5" } });
  const byId = Object.fromEntries(failOpen.map((c) => [c.id, c]));
  eq(byId["classification.fail_open"]?.severity, "warn", "fail-open is a warning");
  for (const cap of ["isn't learned or indexed as text", "get no sandbox tools", "only while no egress domain is approved", "unsandboxed built-in tools", "discovered extensions and context files"]) {
    ok(byId["classification.fail_open"].detail.includes(cap), `the fail_open warning lists the cap: ${cap}`);
  }
  ok(/Confidential/.test(byId["classification.fail_open"].detail), "the memory cap names its level");
  eq(byId["classification.config"]?.severity, "pass", "a valid enabled config passes");
  ok(/none is enforced by this build/.test(byId["classification.fail_open"].detail), "the fail_open warning doesn't claim the caps are enforced yet");
  eq(classificationDoctorChecks({ raw: null }), [], "a null block: no doctor lines");
  ok(!/function|native code/.test(decide(request("restricted", model("openai/gpt-5"), [{ level: "restricted", by: "user", reasons: ["toString", "constructor"] }]), policyOf({ enabled: true, models: { clearance: [{ match: "*", level: "public" }] } })).notice.text), "prototype keys never reach a notice (review S3)");
  eq(decide(request("constructor", model("openai/gpt-5")), policyOf({ enabled: true, levels: [{ id: "low", name: "Low" }, { id: "constructor", name: "C" }], models: { clearance: [{ match: "*", level: "low" }] }, detectors: { credential: { level: "constructor" }, payment_card: { level: "constructor" }, us_ssn: { level: "constructor" }, iban: { level: "constructor" } }, memory: { maxLevel: "low" }, events: { excerptMaxLevel: "low" } })).outcome, "refuse", "a level named constructor has no inherited outcome");
  eq(byId["classification.enforcement"]?.severity, "warn", "the doctor says enforcement isn't wired yet");
  ok(/openai\/gpt-5 → Restricted \(unmatched\)/.test(byId["classification.models"]?.detail ?? ""), "each agent's model and clearance are listed");
  ok(!byId["classification.refused_agents"], "fail-open: no agent would be refused");
  const closed = Object.fromEntries(classificationDoctorChecks({ raw: { enabled: true, models: { clearance: [{ match: "*", level: "public" }] } }, agentModels: { default: "openai/gpt-5" } }).map((c) => [c.id, c]));
  ok(!closed["classification.fail_open"], "a rule below the top: no fail_open warning");
  eq(closed["classification.refused_agents"]?.severity, "warn", "an agent whose model can't see the detectors' levels is listed");
  eq(classificationDoctorChecks({ raw: { enabled: true, defaultLevel: "nope" } })[0].severity, "fail", "an invalid enabled config fails the doctor");
  eq(classificationDoctorChecks({ raw: { enabled: false, defaultLevel: "nope" } })[0].severity, "warn", "an invalid config that is off only warns");
}

console.log(`classification assertions passed (${count})`);
NODE

# 2. The doctor end to end: no classification line without the block, and the warning with it.
export MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/runtime"
unset MINDSTONE_AGENT_CONFIG
./scripts/init-runtime.sh >/dev/null
# A configured route (#561): a fresh install's doctor fails "No model configured", and this leg checks only the classification lines.
node -e 'const fs=require("fs");const p=process.env.MINDSTONE_AGENT_RUNTIME_DIR+"/mindstone/config.json";const c=JSON.parse(fs.readFileSync(p,"utf8"));c.routing={...(c.routing??{}),mode:"mock",defaultModel:"mindstone/mock"};fs.writeFileSync(p,JSON.stringify(c,null,2)+"\n")'
before="$(./scripts/mindstone doctor)"
if grep -q "classification" <<<"$before"; then
  echo "doctor shows a classification line with no classification block" >&2
  exit 1
fi
node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from "node:fs";
const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(path, "utf8"));
config.classification = { enabled: true };
writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
NODE
after="$(./scripts/mindstone doctor)"
grep -q "classification.fail_open" <<<"$after"
grep -q "classification.enforcement" <<<"$after"
grep -q "Result: ok" <<<"$after"
echo "doctor end-to-end passed"
echo "Classification smoke test passed."
