#!/usr/bin/env bash
# Data classification as an admin-editable config section (#324): the Console and the admin API can
# read, turn on, edit and turn off `classification`, with the same rules as config.json.
#   - GET /admin/config/classification: the block as stored, whether it is on and valid, its errors
#     and warnings, fail-open, levels and the doctor's lines; GET /admin/config shows it too
#   - PATCH /admin/config/classification: advanced-settings permission (403 without, audited), a block
#     that doesn't validate can't be turned on (422, nothing written, audited) while one that is off
#     is stored with its problems as warnings; a valid one is written and audited (config_patched);
#     problems never quote the offending value
#   - the detector named "credential" is shown and edited like any setting, not masked as a secret
#   - a round trip of what GET returned changes nothing; `null` removes a key; the next turn uses it
#   - a non-admin role is refused
# Binds base+78. Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-classification-config.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 78))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export CLS_CFG_SERVICE_TOKEN="classification-config-smoke-service-token"
export CLS_CFG_ADMIN_TOKEN="classification-config-smoke-admin-token"
unset PI_CODING_AGENT_DIR MINDSTONE_AGENT_CONFIG
cd "${PROJECT_ROOT}"
echo "== Classification config section smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "CLS_CFG_SERVICE_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "CLS_CFG_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "Mock"}}
c["memory"] = {**c.get("memory", {}), "autoRecall": False}
c.pop("classification", None)
p.write_text(json.dumps(c, indent=2) + "\n")
PY
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done

URL="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || { tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
import fs from "node:fs";
let count = 0;
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const check = (value, message) => { if (!value) fail(message); count += 1; };
const same = (a, b, message) => { if (JSON.stringify(a) !== JSON.stringify(b)) fail(`${message}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`); count += 1; };
const configFile = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const auditFile = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/admin/audit.jsonl`;
const stored = () => JSON.parse(fs.readFileSync(configFile, "utf8")).classification;
const audit = () => (fs.existsSync(auditFile) ? fs.readFileSync(auditFile, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : []);
const headers = (role = "admin") => ({ authorization: `Bearer ${process.env.CLS_CFG_SERVICE_TOKEN}`, "x-mindstone-admin-token": process.env.CLS_CFG_ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" });
const call = async (method, path, body, role) => { const r = await fetch(process.env.URL + path, { method, headers: headers(role), ...(body === undefined ? {} : { body: JSON.stringify(body) }) }); return { status: r.status, body: await r.json().catch(() => ({})) }; };
const patch = (body, role) => call("PATCH", "/admin/config/classification", body, role);
const chat = async (text) => { const r = await fetch(process.env.URL + "/chat/send", { method: "POST", headers: { authorization: `Bearer ${process.env.CLS_CFG_SERVICE_TOKEN}`, "content-type": "application/json" }, body: JSON.stringify({ sessionKey: `agent:default:cfg-${Math.random().toString(36).slice(2)}`, text }) }); return r.json(); };
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";

// Nothing set: GET says so; turns are as before.
let r = await call("GET", "/admin/config/classification");
same([r.status, r.body.classification, r.body.enabled, r.body.valid, r.body.doctor], [200, null, false, true, []], "no block: GET says none, off, valid, no doctor lines");
check(!("classification" in (await chat(`hi ${TOKEN}`))), "no block: a turn carries no classification field");
same((await call("GET", "/admin/config/classification", undefined, "user")).status, 403, "a non-admin role is refused");

// Without the advanced-settings permission: refused and audited, nothing written.
const on = {
  enabled: true,
  models: { clearance: [{ match: "local/big", level: "restricted" }, { match: "*", level: "internal" }] },
  outcomes: { confidential: { uncleared: "route", routeTo: "local/big" }, restricted: { uncleared: "refuse" } },
  detectors: { credential: { level: "restricted" } },
};
r = await patch(on);
same([r.status, stored()], [403, undefined], "without advanced settings: 403, nothing written");
same([(await patch({ enabled: true, defaultLevel: "nope" })).status, stored()], [403, undefined], "without the permission an invalid block gets 403, not the validator's answer");
same((await patch(on, "user")).status, 403, "a non-admin role can't PATCH");
check(audit().some((line) => line.action === "refused" && line.section === "classification" && line.reason === "advanced"), "the refusal is audited");
same((await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" })).status, 200, "advanced settings granted");

// An invalid block can't be turned on (an invalid enabled: true is never stored); one that is off is stored with warnings.
r = await patch({ enabled: true, defaultLevel: "nope" });
same([r.status, stored()], [422, undefined], "an invalid enabled block: 422, not stored");
check(r.body.errors.some((issue) => issue.error.includes("classification.defaultLevel must name a level")), `the 422 names the problem: ${JSON.stringify(r.body.errors)}`);
check(audit().some((line) => line.action === "refused" && line.section === "classification" && line.reason === "classification_invalid"), "the invalid write is audited");
r = await patch({ enabled: false, levels: [{ id: "only", name: "Only" }] });
check(r.status === 200 && r.body.warnings?.some((warning) => warning.startsWith("not valid (classification is off")), `an invalid block that is off is stored, its problems as warnings: ${JSON.stringify(r.body)}`);
same((await patch({ enabled: true })).status, 422, "and it can't be turned on while it doesn't validate");
same((await patch({ levels: null, enabled: null })).status, 200, "removed again");

// A valid block: written, audited, applied on the next turn.
r = await patch(on);
same([r.status, stored().enabled, stored().detectors.credential.level], [200, true, "restricted"], "a valid block is written");
check(r.body.changed.includes("classification.enabled") && r.body.restartRequired === false, "changed paths listed; no restart");
check(audit().some((line) => line.action === "config_patched" && line.section === "classification" && line.advanced.includes("classification.enabled")), "the write is audited, as an advanced change");
const refused = await chat(`deploy with ${TOKEN}`);
same([refused.classification?.outcome, refused.entry?.role], ["refuse", "event"], "the next turn is checked: a credential is refused");
const routed = await chat("card 4111 1111 1111 1111");
same([routed.classification?.outcome, routed.model], ["route", "local/big"], "and a card number is routed");

// GET shows the block, the credential detector included (not masked), and what the gateway makes of it.
r = await call("GET", "/admin/config/classification");
same([r.body.enabled, r.body.valid, r.body.failsOpen, r.body.levels.map((level) => level.id)], [true, true, false, ["public", "internal", "confidential", "restricted"]], "GET: on, valid, not fail-open, the levels");
same(r.body.classification.detectors.credential, { level: "restricted" }, "the credential detector is shown, not masked as a secret");
check(r.body.doctor.some((line) => line.id === "classification.config" && line.severity === "pass"), "GET carries the doctor's lines");
const whole = await call("GET", "/admin/config");
same(whole.body.config.classification.detectors.credential, { level: "restricted" }, "GET /admin/config shows it too");

// A round trip of what GET returned changes nothing.
r = await patch(whole.body.config.classification);
same([r.status, r.body.changed], [200, []], "sending back what GET returned changes nothing");

// An edit that breaks a valid block is refused; the stored block is unchanged.
const before = JSON.stringify(stored());
r = await patch({ outcomes: { confidential: { routeTo: "unknown/model" } } });
same([r.status, JSON.stringify(stored())], [422, before], "an edit that breaks the block is refused and nothing changes");
r = await patch({ detectors: { credential: { level: "secret-level" } } });
same(r.status, 422, "a detector level that isn't a level is refused");
r = await patch({ detectors: { credential: { level: "restricted", token: "x" } } });
same(r.status, 400, "a secret-looking key inside a detector is still treated as a secret");

// Warnings come back; null removes a key; turning it off is an advanced change like any other.
r = await patch({ someTypo: true });
check(r.status === 200 && r.body.warnings?.some((warning) => warning.includes("classification.someTypo")), `an unknown key is stored with a warning: ${JSON.stringify(r.body)}`);
r = await patch({ someTypo: null });
same([r.status, "someTypo" in stored()], [200, false], "null removes a key");
same((await call("POST", "/admin/permissions/advanced", { enabled: false })).status, 200, "advanced settings revoked for a moment");
same([(await patch({ enabled: false })).status, stored().enabled], [403, true], "turning it off needs the permission too");
same([(await patch({ detectors: null })).status, "detectors" in stored()], [403, true], "so does removing a key");
same((await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" })).status, 200, "granted again");
r = await patch({ enabled: false });
same([r.status, stored().enabled], [200, false], "turned off");
check(!("classification" in (await chat(`hi again ${TOKEN}`))), "off: turns carry no classification field");
same((await call("POST", "/admin/permissions/advanced", { enabled: false })).status, 200, "advanced settings revoked");
same((await patch({ enabled: true })).status, 403, "turning it back on needs the permission again");
// A bare value under a masked key (a valid level set, so the detector's own check runs): no answer quotes it.
const bare = JSON.parse(fs.readFileSync(configFile, "utf8"));
bare.classification = { enabled: false, detectors: { credential: { level: "x; hunter2barevalue", note: "n" } } };
fs.writeFileSync(configFile, JSON.stringify(bare, null, 2));
r = await call("GET", "/admin/config/classification");
check(r.body.valid === false && r.body.errors.some((issue) => issue.includes("detectors.credential.level")) && !JSON.stringify(r.body).includes("hunter2barevalue"), `a bare masked value is quoted nowhere (errors, doctor): ${JSON.stringify(r.body.errors)} ${JSON.stringify(r.body.doctor)}`);
check(r.body.doctor.some((line) => line.id === "classification.config" && line.detail.includes("Fix:")), "the doctor line keeps its fix text");
// A block edited on the host that is invalid and on (every turn refused) can be turned off through the API,
// and GET's problems mask what they quote.
const hostEdit = JSON.parse(fs.readFileSync(configFile, "utf8"));
// A bare value under a masked key (no NAME=value shape to catch): only leaving the value out hides it.
hostEdit.classification = { enabled: true, detectors: { credential: { level: "supersecretvalue123", note: "x" } }, levels: [{ id: "DB_PASSWORD=supersecretvalue123", name: "x" }, { id: "b", name: "B" }] };
fs.writeFileSync(configFile, JSON.stringify(hostEdit, null, 2));
same((await chat("hello")).classification?.outcome, "refuse", "control: an invalid enabled block on disk refuses every turn");
same((await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" })).status, 200, "granted again");
r = await call("GET", "/admin/config/classification");
check(r.body.valid === false && r.body.errors.length > 0 && !JSON.stringify(r.body).includes("supersecretvalue123"), `GET shows no value an error quotes: ${JSON.stringify(r.body.errors)}`);
check(r.body.errors.some((issue) => issue.includes("a value that isn't shown")), "the problem still says what is wrong, without the value");
check(r.body.doctor.some((line) => line.id === "classification.config" && line.severity === "fail"), "the doctor line fails");
r = await patch({ enabled: false });
same([r.status, stored().enabled], [200, false], "an invalid enabled block can be turned off");
r = await patch({ enabled: true });
check(r.status === 422 && !JSON.stringify(r.body).includes("supersecretvalue123"), "a 422 doesn't quote the value either");
check(!JSON.stringify(r.body).includes("supersecretvalue123"), "the answer masks what it quotes");
check(!("classification" in (await chat("hello again"))), "and turns run as before");
console.log(`classification config assertions passed (${count})`);
JS
echo "Classification config section smoke test passed."
