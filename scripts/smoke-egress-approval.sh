#!/usr/bin/env bash
# Network proposals (#220): the agent asks for a domain, the owner approves it, and the sandbox's
# egress allow-list gains it. No Docker: core's rules directly, then a native gateway with a stub model.
#   1. A mindstone-network-proposal block is read as one exact domain, normalised as the egress proxy
#      compares names; a wildcard, an address, a single name, a reason that isn't one safe line, and
#      a block that isn't JSON are refused and said; one proposal per reply.
#   2. Only a turn allowed to propose one records it; a domain already allowed (exactly or by a
#      wildcard), already waiting, or over the pending limit is dropped and said.
#   3. Approving adds the domain to sandbox.egress.allow and nothing else: through a symlinked config,
#      keeping its mode. A domain already there adds nothing. A config whose list isn't a list is
#      refused with the card still pending; a decision that can't be recorded takes the domain out
#      again; a card whose domain isn't a domain name, or a caller with no config, is refused.
#   4. Through the gateway: the owner's sandbox turn is told the rule and how to ask, and its block
#      becomes a card; a member's turn, or an owner's with the sandbox off, records none.
#   5. Approving from the Console needs the advanced-settings permission; then the config and the
#      allow-list file the egress proxy reads have the domain at once, and the next turn is told.
#      A rejected card changes nothing. The card's detail carries the domain and reason.
#   6. The CLI on the gateway host approves the same way, audits the domain and who approved, and the
#      gateway's sync hands it to the proxy.
# Binds gateway port base+62; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-egress-approval-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 62))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  [[ -n "${KEEP_SMOKE_RUNTIME:-}" ]] || rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Network proposals smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- 1-3. Core's rules ----------------------------------------------------------
node --input-type=module <<'JS' || fail "core network-proposal checks (see above)"
import fs from "node:fs";
import { extractActionProposals, applyActionProposalDiscipline, approveProposedAction, checkApprovable, ApprovalStore, ApprovalActionError } from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const failures = [];
const is = (label, got, want) => { const a = JSON.stringify(got), b = JSON.stringify(want); if (a !== b) failures.push(`${label}: got ${a}, want ${b}`); };
const block = (body) => "```mindstone-network-proposal\n" + body + "\n```";
const one = (domain, reason = "install packages") => block(JSON.stringify({ domain, reason }));

// 1. Reading a block.
let x = extractActionProposals(`I need it.\n${one(" PyPI.org. ")}`);
is("1: normalised domain", x.egress, { domain: "pypi.org", reason: "install packages" });
is("1: the block is taken out", x.text, "I need it.");
for (const [label, domain] of [["a .local name", "printer.local"], ["an .internal name", "db.internal"], ["a home.arpa name", "nas.home.arpa"], ["a .localhost name", "app.localhost"], ["wildcard", "*.pythonhosted.org"], ["address", "151.101.0.223"], ["IPv6", "[::1]"], ["single name", "localhost"], ["port", "pypi.org:443"], ["numeric last label", "a.123"], ["unicode", "é.com"], ["empty", ""]]) {
  x = extractActionProposals(one(domain));
  is(`1: ${label} not proposed`, x.egress, undefined);
  if (!x.egressProposalError) failures.push(`1: ${label} has no reason given`);
}
is("1: wildcard reason", /wildcard/.test(extractActionProposals(one("*.x.org")).egressProposalError ?? ""), true);
for (const [label, reason] of [["empty", ""], ["two lines", "a\nb"], ["too long", "x".repeat(301)], ["bidi", "fine ‮ txt"], ["zero width", "fi​ne"], ["escape", "a\u001b[2Jb"]]) {
  is(`1: reason ${label} refused`, extractActionProposals(one("pypi.org", reason)).egress, undefined);
}
is("1: not JSON", /JSON/.test(extractActionProposals(block("{nope")).egressProposalError ?? ""), true);
x = extractActionProposals(`${one("pypi.org")}\n${one("files.pythonhosted.org")}`);
is("1: one per reply, the first", [x.egress?.domain, x.egressBlocksDropped], ["pypi.org", 1]);

// 2. Recording it.
const storePath = `${root}/egress-approvals.json`;
const store = new ApprovalStore({ path: storePath });
const discipline = (text, extra = {}) => applyActionProposalDiscipline({ replyText: text, origin: "smoke", agentId: "default", sessionKey: "agent:default:smoke:egress", store, ...extra });
let d = discipline(`Asking.\n${one("pypi.org")}`);
is("2: not allowed: nothing recorded", d.proposals.length, 0);
is("2: not allowed: the block is still taken out", d.text, "Asking.");
d = discipline(`Asking.\n${one("pypi.org")}`, { allowNetwork: true, egressAllowed: () => [] });
is("2: allowed: one sandbox_egress card", d.proposals.map((p) => [p.kind, p.egress?.domain]), [["sandbox_egress", "pypi.org"]]);
is("2: the card says what approving does, for how long, and not the agent's reason", d.proposals[0].summary, "Lets the sandbox connect to pypi.org over HTTP and HTTPS: only this exact host, not its subdomains, in every owner conversation, until it is removed from sandbox.egress.allow in the config.");
is("2: the proposed event names the domain, not the reason", [d.events.at(-1)?.metadata?.domain, d.events.at(-1)?.text.includes("install packages")], ["pypi.org", false]);
const puny = discipline(one("xn--pyp-pma.org"), { allowNetwork: true, egressAllowed: () => [] });
is("2: a punycode name is shown in ASCII first, its Unicode beside", puny.proposals[0]?.summary, 'Lets the sandbox connect to xn--pyp-pma.org (shown in Unicode as "pypì.org") over HTTP and HTTPS: only this exact host, not its subdomains, in every owner conversation, until it is removed from sandbox.egress.allow in the config.');
is("2: a name of one script with accents isn't flagged", puny.proposals[0]?.summary.includes("Careful"), false);
store.decide(puny.proposals[0].id, { status: "rejected", decidedBy: "smoke", now: new Date().toISOString() });
const lookalike = discipline(one("xn--pypal-4ve.com"), { allowNetwork: true, egressAllowed: () => [] });
is("2: a name mixing Latin and Cyrillic letters is flagged", lookalike.proposals[0]?.summary.endsWith("Careful: one part of this name mixes Latin and Cyrillic letters; check it isn't imitating another name."), true);
const { mixedScripts } = await import("./packages/mindstone-core/dist/index.js");
is("2: Ethiopic with Tamil, and Tifinagh with Ethiopic, count as a mix", Boolean(mixedScripts("ሀበ-தமி.com")) && Boolean(mixedScripts("ⴰⵣ-ሀ.com")), true);
is("2: letters every script shares (Common) don't count: katakana with ー, the ʻokina, µ", [mixedScripts("コーヒー.jp"), mixedScripts("ラーメン.jp"), mixedScripts("hawaiʻi.org"), mixedScripts("µx.com")], [undefined, undefined, undefined, undefined]);
is("2: a hyphen and digits don't make a mix", mixedScripts("pypi-2.org"), undefined);
is("2: two scripts the table doesn't list at all (Javanese and Balinese) count as a mix", Boolean(mixedScripts("ꦄᬅ.com")), true);
is("2: ... one unlisted script alone doesn't", mixedScripts("ꦄꦆ.com"), undefined);
store.decide(lookalike.proposals[0].id, { status: "rejected", decidedBy: "smoke", now: new Date().toISOString() });
const japanese = discipline(one("xn--v8j0cwa6gy22xv2ya.jp"), { allowNetwork: true, egressAllowed: () => [] });
is("2: Japanese (Han with kana) isn't flagged", [japanese.proposals.length, japanese.proposals[0]?.summary.includes("Careful")], [1, false]);
store.decide(japanese.proposals[0].id, { status: "rejected", decidedBy: "smoke", now: new Date().toISOString() });
const first = d.proposals[0];
d = discipline(one("pypi.org"), { allowNetwork: true, egressAllowed: () => [] });
is("2: already waiting: dropped and said", [d.proposals.length, /already waiting/.test(d.text)], [0, true]);
d = discipline(one("registry.npmjs.org"), { allowNetwork: true, egressAllowed: () => ["registry.npmjs.org"] });
is("2: already allowed exactly: dropped and said", [d.proposals.length, /can already reach/.test(d.text)], [0, true]);
d = discipline(one("files.pythonhosted.org"), { allowNetwork: true, egressAllowed: () => ["*.pythonhosted.org"] });
is("2: already allowed by a wildcard: dropped", [d.proposals.length, /can already reach/.test(d.text)], [0, true]);
d = discipline(one("pythonhosted.org"), { allowNetwork: true, egressAllowed: () => ["*.pythonhosted.org"] });
is("2: a wildcard doesn't cover its apex: recorded", d.proposals.length, 1);
d = discipline(one("*.evil.org"), { allowNetwork: true, egressAllowed: () => [] });
is("2: a wildcard is said, not recorded", [d.proposals.length, /wasn't saved/.test(d.text)], [0, true]);
for (const name of ["a.org", "b.org", "c.org"]) discipline(one(name), { allowNetwork: true, egressAllowed: () => [] });
d = discipline(one("f.org"), { allowNetwork: true, egressAllowed: () => [] });
is("2: over the pending limit (5): dropped and said", [d.proposals.length, /too many network proposals/.test(d.text)], [0, true]);
d = discipline(one("f.org"), { allowNetwork: true, egressAllowed: () => [], agentId: "other" });
is("2: the limit is per agent", d.proposals.length, 1);

// 3. Approving it.
fs.mkdirSync(`${root}/cfg`, { recursive: true });
const realConfig = `${root}/cfg/real.json`;
const linkConfig = `${root}/cfg/config.json`;
const base = { gateway: { port: 1 }, sandbox: { enabled: true, commandTimeoutSeconds: 60, egress: { allow: ["registry.npmjs.org"], note: "kept" } }, other: [1, 2] };
fs.writeFileSync(realConfig, JSON.stringify(base));
fs.chmodSync(realConfig, 0o640);
fs.symlinkSync(realConfig, linkConfig);
const refusedCode = (fn) => { try { fn(); return "no error"; } catch (error) { return error instanceof ApprovalActionError ? error.code : String(error); } };
const approve = (id, options = {}) => approveProposedAction(store, checkApprovable(store, id), { decidedBy: "smoke", memoryDir: `${root}/mem`, configPath: linkConfig, ...options });
const r = approve(first.id);
is("3: approved and added", [r.kind, r.domain, r.added], ["sandbox_egress", "pypi.org", true]);
const after = JSON.parse(fs.readFileSync(realConfig, "utf8"));
is("3: only the list changed", after, { ...base, sandbox: { ...base.sandbox, egress: { ...base.sandbox.egress, allow: ["registry.npmjs.org", "pypi.org"] } } });
is("3: the symlink is still a symlink", fs.lstatSync(linkConfig).isSymbolicLink(), true);
is("3: the mode is kept", (fs.statSync(realConfig).mode & 0o777).toString(8), "640");
is("3: the card is approved", store.get(first.id)?.status, "approved");
const again = store.propose({ kind: "sandbox_egress", connectorId: "smoke", agentId: "default", summary: "again", egress: { domain: "PYPI.ORG".toLowerCase(), reason: "again" } });
is("3: a domain already allowed is refused at approve", refusedCode(() => approve(again.id)), "already_allowed");
is("3: ... and stays pending", store.get(again.id)?.status, "pending");
const local = store.propose({ kind: "sandbox_egress", connectorId: "smoke", agentId: "default", summary: "x", egress: { domain: "db.internal", reason: "hand-edited" } });
is("3: a local name is refused at approve too", refusedCode(() => approve(local.id)), "unsafe_domain");
const bad = store.propose({ kind: "sandbox_egress", connectorId: "smoke", agentId: "default", summary: "bad", egress: { domain: "10.0.0.1", reason: "hand-edited" } });
is("3: a card whose domain isn't a domain name is refused", refusedCode(() => approve(bad.id)), "unsafe_domain");
const noCfg = store.propose({ kind: "sandbox_egress", connectorId: "smoke", agentId: "default", summary: "x", egress: { domain: "x.org", reason: "x" } });
is("3: no config, refused", refusedCode(() => approve(noCfg.id, { configPath: undefined })), "no_config");
const brokenText = JSON.stringify({ sandbox: { egress: { allow: "pypi.org" } } });
fs.writeFileSync(realConfig, brokenText);
is("3: a list that isn't a list is refused", refusedCode(() => approve(noCfg.id)), "config_unwritable");
is("3: ... and the file is unchanged", fs.readFileSync(realConfig, "utf8"), brokenText);
is("3: ... and the card is still pending", store.get(noCfg.id)?.status, "pending");
fs.writeFileSync(realConfig, JSON.stringify(base));
class RefusingStore extends ApprovalStore { decide() { throw new ApprovalActionError("the card changed meanwhile", "changed", 409); } }
const refusing = new RefusingStore({ path: storePath });
is("3: a decision that can't be recorded is refused", refusedCode(() => approveProposedAction(refusing, checkApprovable(refusing, noCfg.id), { decidedBy: "smoke", memoryDir: `${root}/mem`, configPath: linkConfig })), "changed");
is("3: ... and the domain is taken out again", JSON.parse(fs.readFileSync(realConfig, "utf8")).sandbox.egress.allow, ["registry.npmjs.org"]);
// The same card approved by another approve at once (the CLI and the Console): this one's decision
// loses, but the card is approved, and that approval relies on the domain, so it stays.
class LosingStore extends ApprovalStore { decide(id, decision) { super.decide(id, decision); throw new ApprovalActionError("already approved by the other approve", "already_decided", 409); } }
const losing = new LosingStore({ path: storePath });
is("3: an approve that lost to the same card's other approve is refused", refusedCode(() => approveProposedAction(losing, checkApprovable(losing, noCfg.id), { decidedBy: "smoke", memoryDir: `${root}/mem`, configPath: linkConfig })), "already_decided");
is("3: ... and the domain stays, as the card is approved", JSON.parse(fs.readFileSync(realConfig, "utf8")).sandbox.egress.allow, ["registry.npmjs.org", "x.org"]);

if (failures.length) { console.error("FAIL:\n  " + failures.join("\n  ")); process.exit(1); }
console.log("core network-proposal checks passed");
JS

# --- 4-5. Through the gateway -----------------------------------------------------
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl" STUB_OPENAI_SENTINELS="mindstone-network-proposal,(now: none yet),(now: pypi.org)"
: >"${STUB_OPENAI_RECORD}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
mkdir -p "${TEMP_RUNTIME}/work"
printf 'egress-smoke-sandbox-token-0123456789abcdef0123456789abcdef\n' >"${TEMP_RUNTIME}/sandbox-token"
export MINDSTONE_SANDBOX_TOKEN_FILE="${TEMP_RUNTIME}/sandbox-token" MINDSTONE_SANDBOX_URL="http://127.0.0.1:9"
export MINDSTONE_EGRESS_ALLOW_FILE="${TEMP_RUNTIME}/egress/allow.json"
export EGRESS_SMOKE_ADMIN_TOKEN="egress-smoke-admin-token-0123456789abcdef" EGRESS_SMOKE_TOKEN="egress-smoke-service-token-0123456789abcdef"
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "EGRESS_SMOKE_TOKEN" }, admin: { tokenEnv: "EGRESS_SMOKE_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", pi: { agentDir: root + "/pi-agent", noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/m1" } };
c.sandbox = { enabled: true };
c.workspace = { root: root + "/work" };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:${GATEWAY_PORT}/health" 2>/dev/null && break; sleep 0.5; done
curl -s -o /dev/null "http://127.0.0.1:${GATEWAY_PORT}/health" || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway network-proposal checks (see above)"
import fs from "node:fs";
import { createServer } from "node:http";
import { connect } from "node:net";
const { startProxy } = await import(`${process.cwd()}/sandbox/egress/proxy.mjs`);
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
// The egress proxy on the allow-list file this gateway writes, with a stub DNS answering a public
// address and a stub upstream standing in for the internet, so "passes" is observable offline.
const upstreamSeen = [];
const upstream = createServer();
upstream.on("connect", (req, socket) => { upstreamSeen.push(req.url); socket.end("HTTP/1.1 200 Connection Established\r\n\r\n"); });
await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
const proxy = await startProxy({ port: 0, host: "127.0.0.1", allowFile: process.env.MINDSTONE_EGRESS_ALLOW_FILE, upstream: { host: "127.0.0.1", port: upstream.address().port }, resolve: async () => ["151.101.0.223"] });
const tunnel = (target) => new Promise((resolve) => {
  const socket = connect(proxy.address().port, "127.0.0.1", () => socket.write(`CONNECT ${target} HTTP/1.1\r\nhost: ${target}\r\n\r\n`));
  let data = "";
  socket.on("data", (chunk) => { data += chunk; });
  socket.on("close", () => resolve(data));
  socket.on("error", () => resolve(data));
  setTimeout(() => socket.destroy(), 3000);
});
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const records = () => fs.readFileSync(process.env.STUB_OPENAI_RECORD, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((r) => r.trigger);
const approvalsFile = `${root}/mindstone/approvals/actions.json`;
const egressCards = () => { try { return JSON.parse(fs.readFileSync(approvalsFile, "utf8")).actions.filter((a) => a.kind === "sandbox_egress"); } catch { return []; } };
const permsFile = `${root}/mindstone/admin/permissions.json`;
async function chat(role, conversation, text) {
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, {
    method: "POST",
    headers: { authorization: `Bearer ${process.env.EGRESS_SMOKE_TOKEN}`, "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}`, "x-mindstone-conversation-id": conversation },
    body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }),
  });
  const raw = await res.text();
  if (res.status !== 200) fail(`${conversation}: status ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
const admin = (method, path, body) => fetch(`${process.env.BASE}${path}`, {
  method,
  headers: { authorization: `Bearer ${process.env.EGRESS_SMOKE_TOKEN}`, "x-mindstone-admin-token": process.env.EGRESS_SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" },
  ...(body ? { body: JSON.stringify(body) } : {}),
}).then(async (res) => ({ status: res.status, body: await res.json().catch(() => ({})) }));

// 4. The owner's sandbox turn: told the rule, its block becomes a card.
if (!fs.existsSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE)) fail("4: the gateway did not write the allow-list file at start");
if (JSON.stringify(JSON.parse(fs.readFileSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE, "utf8")).allow) !== "[]") fail("4: the allow-list should start empty");
let reply = await chat("admin", "n1", "Q-NETWORK");
if (reply.includes("mindstone-network-proposal") || !reply.includes("NETWORK-ASKED")) fail("4: the block should be taken out of the owner's reply: " + reply);
const asked = records().find((r) => r.trigger === "Q-NETWORK");
if (!asked?.tools.includes("bash")) fail("4: the owner's sandbox turn should have bash: " + JSON.stringify(asked));
if (!asked.sentinels.includes("mindstone-network-proposal") || !asked.sentinels.includes("(now: none yet)")) fail("4: the owner's sandbox turn was not told the network rule and how to ask: " + JSON.stringify(asked.sentinels));
let cards = egressCards();
if (cards.length !== 1 || cards[0].egress?.domain !== "pypi.org" || cards[0].status !== "pending") fail("4: one pending card for pypi.org expected: " + JSON.stringify(cards));
const card = cards[0];
reply = await chat("admin", "n1w", "Q-NETWORK-WILD");
if (egressCards().length !== 1 || !reply.includes("wasn't saved")) fail("4: a wildcard is said, not recorded: " + reply);
// A domain nothing has asked for yet, so only the turn's own rule can stop it.
reply = await chat("user", "n2", "Q-NETWORK-NPM");
if (reply.includes("mindstone-network-proposal") || reply.includes("wasn't saved") || egressCards().length !== 1) fail("4: a member's turn must record no card, show no block and say nothing about it: " + reply);
// An App Engine run: an owner run with a scope, and a tenant's. Neither proposes.
for (const [label, extra] of [["an owner run with a scope", {}], ["a tenant run", { appId: "smoke-app" }]]) {
  const run = await fetch(`${process.env.BASE}/agents/default/runs`, { method: "POST", headers: { authorization: `Bearer ${process.env.EGRESS_SMOKE_TOKEN}`, "content-type": "application/json" }, body: JSON.stringify({ input: "Q-NETWORK-NPM", ...extra }) });
  const text = await run.text();
  if (run.status !== 200 || !text.includes("NETWORK-NPM-ASKED")) fail(`4: ${label} didn't answer: ${run.status} ${text.slice(0, 300)}`);
  if (text.includes("mindstone-network-proposal") || text.includes("wasn't saved") || egressCards().length !== 1) fail(`4: ${label} must record no card and show no block: ${text.slice(0, 300)}`);
}
// The scoped owner run had the sandbox's tools, but wasn't told how to propose: it can't.
const scopedAsked = records().filter((r) => r.trigger === "Q-NETWORK-NPM" && r.tools.includes("bash"));
if (scopedAsked.length !== 1 || scopedAsked[0].sentinels.includes("mindstone-network-proposal") || !scopedAsked[0].sentinels.includes("(now: none yet)")) fail("4: the scoped owner run should see what it can reach, not how to propose: " + JSON.stringify(scopedAsked));
setConfig((c) => { c.sandbox.enabled = false; });
reply = await chat("admin", "n3", "Q-NETWORK-NPM");
if (reply.includes("mindstone-network-proposal") || reply.includes("wasn't saved") || egressCards().length !== 1) fail("4: an owner's turn with the sandbox off must record no card: " + reply);
setConfig((c) => { c.sandbox.enabled = true; });

let through = await tunnel("pypi.org:443");
if (!through.startsWith("HTTP/1.1 403") || !through.includes("mindstone-network-proposal") || upstreamSeen.length) fail("4: a proposed domain must stay blocked until approved, and the refusal says how to ask: " + through);

// 5. Approving from the Console.
const detail = await admin("GET", `/admin/approvals/${card.id}`);
if (detail.status !== 200 || detail.body.action?.egress?.domain !== "pypi.org" || !detail.body.action?.egress?.reason) fail("5: the card's detail should carry the domain and reason: " + JSON.stringify(detail));
fs.mkdirSync(`${root}/mindstone/admin`, { recursive: true });
fs.writeFileSync(permsFile, JSON.stringify({ advancedSettings: false }));
let res = await admin("POST", `/admin/approvals/${card.id}/approve`, {});
if (res.status !== 403 || res.body.code !== "advanced") fail("5: approving without the advanced-settings permission should be refused, with code advanced: " + JSON.stringify(res));
if (egressCards()[0].status !== "pending" || (readConfig().sandbox?.egress?.allow ?? []).length !== 0) fail("5: a refused approve changed something");
const now = Date.now();
fs.writeFileSync(permsFile, JSON.stringify({ advancedSettings: true, grantedBy: "smoke-admin", grantedAt: new Date(now - 60_000).toISOString(), expiresAt: new Date(now + 3_600_000).toISOString() }));
res = await admin("POST", `/admin/approvals/${card.id}/approve`, {});
if (res.status !== 200 || res.body.result?.domain !== "pypi.org") fail("5: the approve failed: " + JSON.stringify(res));
// Read at once, before the sync's next tick: the approve writes it.
const allowNow = JSON.parse(fs.readFileSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE, "utf8")).allow;
if (JSON.stringify(allowNow) !== JSON.stringify(["pypi.org"])) fail("5: the egress proxy's allow-list should have pypi.org at once: " + JSON.stringify(allowNow));
if (JSON.stringify(readConfig().sandbox.egress.allow) !== JSON.stringify(["pypi.org"])) fail("5: the config should list pypi.org: " + JSON.stringify(readConfig().sandbox));
if (egressCards()[0].status !== "approved") fail("5: the card should be approved");
through = await tunnel("pypi.org:443");
if (!through.startsWith("HTTP/1.1 200") || JSON.stringify(upstreamSeen) !== JSON.stringify(["151.101.0.223:443"])) fail("5: once approved, the proxy should let pypi.org through: " + through + " " + JSON.stringify(upstreamSeen));
const audit = fs.readFileSync(`${root}/mindstone/admin/audit.jsonl`, "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((e) => e.action === "approval_approved");
if (audit.at(-1)?.domain !== "pypi.org" || audit.at(-1)?.userId !== "smoke-admin" || JSON.stringify(audit).includes("install the report")) fail("5: the audit should name the domain and who approved, never the reason: " + JSON.stringify(audit));
fs.writeFileSync(process.env.STUB_OPENAI_RECORD, "");
await chat("admin", "n4", "Q-ECHO");
const told = records().find((r) => r.trigger === "Q-ECHO");
if (!told?.sentinels.includes("(now: pypi.org)")) fail("5: the next turn should be told pypi.org is reachable: " + JSON.stringify(told?.sentinels));
// A rejected card changes nothing.
const other = (() => { const store = JSON.parse(fs.readFileSync(approvalsFile, "utf8")); return store; })();
setConfig((c) => { c.sandbox.egress.allow = []; });
await new Promise((r) => setTimeout(r, 3500));
reply = await chat("admin", "n5", "Q-NETWORK");
const second = egressCards().find((a) => a.status === "pending");
if (!second) fail("5: a new card for pypi.org should be proposed once it was removed: " + reply);
res = await admin("POST", `/admin/approvals/${second.id}/reject`, {});
if (res.status !== 200) fail("5: the reject failed: " + JSON.stringify(res));
if ((readConfig().sandbox.egress.allow ?? []).length !== 0) fail("5: a rejected card must not add the domain");
// The CLI on the gateway host approves the same way: the config, then the allow-list (by the sync).
await chat("admin", "n6", "Q-NETWORK-NPM");
const npmCard = egressCards().find((c) => c.status === "pending" && c.egress?.domain === "registry.npmjs.org");
if (!npmCard) fail("6: no pending card for registry.npmjs.org");
const { execFileSync } = await import("node:child_process");
let cliOut = "";
try {
  cliOut = execFileSync(process.execPath, [`${process.cwd()}/packages/mindstone-cli/dist/index.js`, "approvals", "approve", npmCard.id, "--yes"], { env: { ...process.env, USER: "smoke-host" }, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
} catch (error) {
  fail("6: the CLI approve failed: " + String(error.stderr ?? error.message).slice(0, 400));
}
if (!cliOut.includes("the sandbox may now reach registry.npmjs.org")) fail("6: the CLI approve didn't say what it did: " + cliOut);
if (!readConfig().sandbox.egress.allow.includes("registry.npmjs.org")) fail("6: the CLI approve didn't add the domain to the config: " + JSON.stringify(readConfig().sandbox));
const decided = fs.readdirSync(`${root}/mindstone/transcripts`).flatMap((n) => fs.readFileSync(`${root}/mindstone/transcripts/${n}`, "utf8").trim().split("\n").map((l) => JSON.parse(l))).filter((e) => e.metadata?.event === "approval_decided" && e.metadata?.approvalId === npmCard.id);
if (decided.length !== 1 || decided[0].metadata.domain !== "registry.npmjs.org" || decided[0].metadata.decidedBy !== "smoke-host" || decided[0].text.includes("npm packages")) fail("6: the CLI's audit event should name the domain and who approved, never the reason: " + JSON.stringify(decided));
let synced = false;
for (let i = 0; i < 20 && !synced; i += 1) { await new Promise((r) => setTimeout(r, 300)); synced = JSON.parse(fs.readFileSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE, "utf8")).allow.includes("registry.npmjs.org"); }
if (!synced) fail("6: the gateway's sync didn't hand the CLI's approval to the proxy within 6 s");
proxy.close(); upstream.close();
console.log("gateway network-proposal checks passed");
JS
echo "PASS: network proposals: read as one exact domain, recorded only for the owner's sandbox turns, approved into sandbox.egress.allow (advanced-settings permission, symlink and mode kept, undone if the decision fails) and handed to the egress proxy at once"
