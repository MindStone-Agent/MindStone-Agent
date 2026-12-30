// The rows of scripts/smoke-api-error-codes.sh (#845): the gateway's /admin/* and /user/* error answers carry the code
// docs/gateway/API_REFERENCE.md lists, beside the message they always had. Run by the .sh, which starts the gateway.
//   EC1  the service token: missing or wrong, on /admin and /user (gateway_auth_required)
//   EC2  the admin gate: the admin credential and the admin API off (admin_credential_required, admin_api_disabled), on
//        /admin and on /user; the admin role (admin_role_required), on /admin (/user takes any role)
//   EC3  /user: Users' agents off (user_api_disabled, with the plain "not found" text; the unlink still answers 200),
//        a route that doesn't exist on /user and on /admin (endpoint_not_found), no user named (user_required)
//   EC4  an admin write: no x-mindstone-user-id (user_id_required), a body that isn't JSON or isn't an object
//   EC5  an admin write refused with an audit reason: the reason is the code (USER.md: etag_required, advanced)
//   EC6  /admin/config: a section that can't be changed, a config file that doesn't load (config_unreadable)
//   EC7  the admin reads' not found: a file, an approval, a skill, a persona, a workflow, a draft
//   EC8  /admin/teams: a revoke naming no account (user_invalid), an Admin list not from the Console (not_the_console)
//   EC9  /user/teams: the link's agent set with no link (not_linked, as it shipped), a method a route doesn't take
//   EC10 /user/agents: a name refused (name_invalid), another User's agent (agent_unavailable)
//   EC11 /user/agents/<id>/…: an agent's data route refused with an audit reason (invalid), another User's agent
//   EC12 /admin/usage: a non-admin with no user (user_id_required), the price table for a non-admin (admin_role_required)
//   EC13 an answer whose route names no code gets its status's generic code (bad_request, method_not_allowed), on
//        /admin and on /user
//   EC14 a path outside /admin and /user has no code added: a route that doesn't exist, and the service token's refusal
//   EC15 every /admin and /user error answer this run saw has a code from API_REFERENCE.md's list
//   One row per route family, each refused at a check of the family's own (advanced: the permission is never granted):
//   EC16 /admin/mcp: a server removed (advanced)
//   EC17 /admin/agents: a new agent with a field the route doesn't take (field_invalid)
//   EC18 /admin/providers: an enterprise endpoint kind that doesn't exist (unknown_kind)
//   EC19 /admin/auth: a provider that takes no API key (unknown_provider)
//   EC20 /admin/secrets: a secret deleted (advanced)
//   EC21 /admin/knowledgebases: pasted text into the shared Documents (unsupported_kind)
//   EC22 /admin/updates: an update request withdrawn when none waits (no_request)
//   EC23 /admin/connectors: the Teams test (advanced)
//   EC24 /admin/skill-defaults: a trim naming qa (default_skill)
//   EC25 /admin/tools/shell: shell tools set (advanced)
//   EC26 /admin/onboarding: setup finished (advanced)
//   EC27 /admin/restart: a restart with no supervisor declared (no_supervisor)
//   EC28 /admin/classification: a conversation's level reset, classification on for the row (advanced); off, no route
//   EC29 /admin/conversations: a plan for an id that isn't one (conversation_invalid), with no user (user_id_required),
//        for a conversation with no plan (plan_not_found)
//   EC30 /admin/memory: an embedding provider checked (advanced)
//   EC31 /admin/users-agents: the switch with an empty body (invalid_body), and turned on (advanced)
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { IDENTITY_HEADERS, signedHeaders } from "./lib/sign-identity.mjs";

const BASE = process.env.BASE;
const CONFIG = process.env.CONFIG;
const { privateKey } = JSON.parse(process.env.EC_IDENTITY_KEYS);
const failures = [];
const F = (row, text) => failures.push(`FAIL ${row}: ${text}`);

// The documented codes: the table under "## Error codes" in API_REFERENCE.md.
const doc = readFileSync(join(process.env.PROJECT_ROOT, "docs/gateway/API_REFERENCE.md"), "utf8");
const at = doc.search(/\n## Error codes/);
const section = at < 0 ? "" : doc.slice(at + 1).split(/\n## /)[0];
const DOCUMENTED = new Set([...section.matchAll(/^\| `([a-z][a-z0-9_]*)` \|/gm)].map((m) => m[1]));
if (DOCUMENTED.size === 0) F("setup", "API_REFERENCE.md lists no error codes");

const seen = [];
const sign = (method, target, bodyText, headers) => {
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
  if (Object.keys(identity).length === 0) return headers;
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, scope: "request", method, target, body: bodyText ?? null }) };
};
const as = (user, role = "admin") => ({ "x-mindstone-admin-token": process.env.EC_ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
const ADMIN = { "x-mindstone-admin-token": process.env.EC_ADMIN_TOKEN, "x-mindstone-user-role": "admin" };
async function call(method, path, headers = {}, body, { token = process.env.EC_GATEWAY_TOKEN, raw } = {}) {
  const text = raw ?? (body === undefined ? undefined : JSON.stringify(body));
  const base = { ...(token ? { authorization: `Bearer ${token}` } : {}), "content-type": "application/json", ...headers };
  const res = await fetch(BASE + path, { method, headers: sign(method, path, text, base), ...(text === undefined ? {} : { body: text }) });
  const out = await res.text();
  let json;
  try { json = JSON.parse(out); } catch {}
  const answer = { method, path, status: res.status, text: out, json };
  seen.push(answer);
  return answer;
}
/** The answer is refused with this status, this message (as before #845) and this code. */
function refused(row, what, answer, status, error, code) {
  const got = `${answer.status} ${answer.text.slice(0, 240)}`;
  if (answer.status !== status) return F(row, `${what}: status ${got}, want ${status}`);
  if (answer.json?.ok !== false) F(row, `${what}: ok isn't false: ${got}`);
  if (error !== undefined && (error instanceof RegExp ? !error.test(answer.json?.error ?? "") : answer.json?.error !== error)) F(row, `${what}: the message changed: ${got}`);
  if (answer.json?.code !== code) F(row, `${what}: code ${JSON.stringify(answer.json?.code)}, want ${code}: ${got}`);
}
const editConfig = (change) => {
  const c = JSON.parse(readFileSync(CONFIG, "utf8"));
  change(c);
  writeFileSync(CONFIG, JSON.stringify(c, null, 2));
};

// EC1: the service token.
for (const path of ["/admin/status", "/user/agents"]) {
  refused("EC1", `no service token on ${path}`, await call("GET", path, as("user-e", "user"), undefined, { token: null }), 401, "missing or invalid bearer token", "gateway_auth_required");
  refused("EC1", `a wrong service token on ${path}`, await call("GET", path, as("user-e", "user"), undefined, { token: "wrong-token-0123456789" }), 401, "missing or invalid bearer token", "gateway_auth_required");
}

// EC2: the admin gate.
for (const path of ["/admin/status", "/user/agents"]) {
  refused("EC2", `a wrong admin credential on ${path}`, await call("GET", path, { ...as("user-e", "user"), "x-mindstone-admin-token": "wrong-admin-0123456789" }), 401, "the admin API needs the admin credential", "admin_credential_required");
}
refused("EC2", "the user role on /admin/status", await call("GET", "/admin/status", as("user-e", "user")), 403, "the admin API needs the admin role", "admin_role_required");
editConfig((c) => { delete c.gateway.admin; });
try {
  for (const path of ["/admin/status", "/user/agents"]) {
    refused("EC2", `the admin API off, ${path}`, await call("GET", path, as("user-e", "user")), 404, "the admin API is not enabled on this gateway", "admin_api_disabled");
  }
} finally {
  editConfig((c) => { c.gateway.admin = { tokenEnv: "EC_ADMIN_TOKEN" }; });
}
if ((await call("GET", "/admin/status", as("user-a"))).status !== 200) F("EC2", "control: the admin API back on doesn't answer an Admin");

// EC3: /user.
editConfig((c) => { c.multiUser.enabled = false; });
try {
  for (const [method, path] of [["GET", "/user/agents"], ["POST", "/user/agents"], ["GET", "/user/teams/link"], ["PUT", "/user/teams/link"], ["GET", "/user/agents/ua-e1/memory/learned"]]) {
    refused("EC3", `Users' agents off, ${method} ${path}`, await call(method, path, as("user-e", "user"), method === "GET" ? undefined : {}), 404, "not found", "user_api_disabled");
  }
  const unlink = await call("DELETE", "/user/teams/link", as("user-e", "user"));
  if (unlink.status !== 200 || unlink.json?.ok !== true) F("EC3", `Users' agents off, the unlink: ${unlink.status} ${unlink.text}`);
} finally {
  editConfig((c) => { c.multiUser.enabled = true; });
}
refused("EC3", "a /user route that doesn't exist", await call("GET", "/user/no-such-route", as("user-e", "user")), 404, "not found", "endpoint_not_found");
refused("EC3", "an /admin route that doesn't exist", await call("GET", "/admin/no-such-route", as("user-a")), 404, "unknown admin endpoint", "endpoint_not_found");
refused("EC3", "an /admin write route that doesn't exist", await call("POST", "/admin/no-such-route", as("user-a"), {}), 404, "unknown admin endpoint", "endpoint_not_found");
refused("EC3", "/user with no user named", await call("GET", "/user/agents", ADMIN), 400, /x-mindstone-user-id/, "user_required");

// EC4: an admin write.
refused("EC4", "a write with no user id", await call("POST", "/admin/memory/settings", ADMIN, { enabled: true }), 400, "admin writes need x-mindstone-user-id", "user_id_required");
refused("EC4", "a body that isn't JSON", await call("POST", "/admin/memory/settings", as("user-a"), undefined, { raw: "{not json" }), 400, "invalid JSON body", "body_invalid_json");
refused("EC4", "a body that isn't an object", await call("POST", "/admin/memory/settings", as("user-a"), [1, 2]), 400, "the body must be a JSON object", "body_not_object");

// EC5: an admin write refused with an audit reason.
refused("EC5", "USER.md without If-Match", await call("PATCH", "/admin/user", as("user-a"), { markdown: "x" }), 428, "send the etag read with USER.md (If-Match)", "etag_required");
refused("EC5", "USER.md without the advanced-settings permission", await call("PATCH", "/admin/user", { ...as("user-a"), "if-match": "\"etag\"" }, { markdown: "x" }), 403, "changing USER.md needs the advanced-settings permission", "advanced");
const audit = readFileSync(join(process.env.DATA, "admin/audit.jsonl"), "utf8").trim().split("\n").map((line) => JSON.parse(line));
if (!audit.some((entry) => entry.action === "refused" && entry.reason === "advanced" && entry.target === "user_md")) F("EC5", "the advanced refusal isn't audited with its reason");

// EC6: /admin/config.
refused("EC6", "a config section that can't be changed", await call("PATCH", "/admin/config/nosuchsection", as("user-a"), {}), 404, "unknown or read-only config section: nosuchsection", "config_section_not_found");
const configText = readFileSync(CONFIG, "utf8");
writeFileSync(CONFIG, "{ not json");
try {
  refused("EC6", "the config file doesn't load", await call("GET", "/admin/config", as("user-a")), 503, "the config file doesn't load; run mindstone doctor on the gateway host", "config_unreadable");
} finally {
  writeFileSync(CONFIG, configText);
}

// EC7: the admin reads' not found.
for (const [method, path, error, code] of [
  ["GET", "/admin/files/f-0000000000000000", "no such file, or it has expired", "file_not_found"],
  ["GET", "/admin/approvals/00000000-0000-4000-8000-000000000000", 'no proposed action matches id "00000000-0000-4000-8000-000000000000"', "not_found"],
  ["GET", "/admin/skills/no-such-skill", /no-such-skill/, "not_found"],
  ["GET", "/admin/personas/no-such-persona", 'no persona named "no-such-persona" that loads', "persona_not_found"],
  ["GET", "/admin/workflows/no-such-workflow", 'no workflow named "no-such-workflow" that loads', "workflow_not_found"],
  ["DELETE", "/admin/skills/drafts/no-such-draft", 'no draft named "no-such-draft"', "draft_not_found"],
]) refused("EC7", `${method} ${path}`, await call(method, path, as("user-a")), 404, error, code);

// EC8: /admin/teams.
refused("EC8", "a revoke naming no account", await call("DELETE", "/admin/teams/links/%E0%A4%A", as("user-a")), 400, "name the account by its user id", "user_invalid");
refused("EC8", "an Admin list not from the Console", await call("POST", "/admin/teams/admins", as("user-a"), {}), 403, undefined, "not_the_console");

// EC9: /user/teams.
refused("EC9", "the link's agent with no link", await call("PUT", "/user/teams/link", as("user-e", "user"), { agentId: null }), 404, "Your account isn't linked to a Teams account yet. Get a code and send it to the bot in a Teams 1:1 chat first.", "not_linked");
refused("EC9", "a link code asked with GET", await call("GET", "/user/teams/link-code", as("user-e", "user")), 405, "This route takes POST.", "method_not_allowed");

// EC10: /user/agents.
refused("EC10", "a blank name", await call("POST", "/user/agents", as("user-e", "user"), { name: "  ", model: "x/y" }), 422, undefined, "name_invalid");
refused("EC10", "another User's agent", await call("PATCH", "/user/agents/ua-e1", { ...as("user-f", "user"), "if-match": "\"x\"" }, { name: "Mine" }), 404, "there is no agent with that id that this request can use", "agent_unavailable");

// EC11: /user/agents/<id>/….
refused("EC11", "an undo naming no learned memory", await call("POST", "/user/agents/ua-e1/memory/learned/not%20an%20id/undo", as("user-e", "user"), {}), 400, "not a learned memory id", "invalid");
refused("EC11", "another User's agent's data", await call("GET", "/user/agents/ua-e1/memory/learned", as("user-f", "user")), 404, "there is no agent with that id that this request can use", "agent_unavailable");

// EC12: /admin/usage.
refused("EC12", "a non-admin's usage with no user", await call("GET", "/admin/usage/summary", { ...ADMIN, "x-mindstone-user-role": "user" }), 400, "a non-admin's usage needs x-mindstone-user-id", "user_id_required");
refused("EC12", "the price table for a non-admin", await call("GET", "/admin/usage/prices", as("user-e", "user")), 403, "the price table is for admins", "admin_role_required");

// EC13: no code named by the route: its status's generic code.
refused("EC13", "a log read with a bad line count", await call("GET", "/admin/logs?lines=0", as("user-a")), 400, "lines must be a whole number from 1 to 500", "bad_request");
refused("EC13", "the usage report with a bad grouping", await call("GET", "/admin/usage/summary?groupBy=nope", as("user-a")), 400, /groupBy is one of/, "bad_request");
refused("EC13", "the Users' agents switch with POST", await call("POST", "/admin/users-agents", as("user-a"), {}), 405, "Users' agents are read with GET and switched with PUT", "method_not_allowed");
refused("EC13", "a User agent's learned memories with a bad limit", await call("GET", "/user/agents/ua-e1/memory/learned?limit=0", as("user-e", "user")), 400, "limit is a whole number from 1 to 100; before is a learned memory id", "bad_request");

// EC14: outside /admin and /user, the answer is as it was.
const outside = await call("GET", "/no-such-route", as("user-a"));
if (outside.status !== 404 || outside.text !== JSON.stringify({ ok: false, error: "not found" }, null, 2)) F("EC14", `a path outside /admin and /user: ${outside.status} ${outside.text}`);
for (const path of ["/v1/models", "/status"]) {
  const noToken = await call("GET", path, {}, undefined, { token: null });
  if (noToken.status !== 401 || noToken.text !== JSON.stringify({ ok: false, error: "missing or invalid bearer token" }, null, 2)) F("EC14", `no service token on ${path}: ${noToken.status} ${noToken.text}`);
}

// EC16 to EC31: one row per route family, each refused at a check of that family's own, before anything is changed.
// The advanced-settings permission is never granted in this run, so a write that needs it is refused with advanced.

// EC16: /admin/mcp.
refused("EC16", "removing an MCP server without the advanced-settings permission", await call("DELETE", "/admin/mcp/servers/ec-none", as("user-a")), 403, "changing MCP servers needs the advanced-settings permission", "advanced");

// EC17: /admin/agents.
refused("EC17", "a new agent with a field the route doesn't take", await call("POST", "/admin/agents", as("user-a"), { bogus: 1 }), 422, "bogus isn't a field of this route. It takes: name, purpose, model, persona, access, talks, pairs, askSelf, identity.", "field_invalid");

// EC18: /admin/providers.
refused("EC18", "an enterprise endpoint kind that doesn't exist", await call("POST", "/admin/providers/enterprise/no-such-kind", as("user-a"), {}), 404, "unknown enterprise endpoint kind: no-such-kind", "unknown_kind");

// EC19: /admin/auth.
refused("EC19", "a provider that takes no API key", await call("POST", "/admin/auth/no-such-provider", as("user-a"), { secret: "ec-key" }), 404, "not a hosted provider that takes an API key: no-such-provider", "unknown_provider");

// EC20: /admin/secrets.
refused("EC20", "deleting a secret without the advanced-settings permission", await call("DELETE", "/admin/secrets/ec-no-such-secret", as("user-a")), 403, "deleting a secret needs the advanced-settings permission", "advanced");

// EC21: /admin/knowledgebases.
refused("EC21", "pasted text into the shared Documents", await call("POST", "/admin/knowledgebases/documents/sources", as("user-a"), { kind: "text", name: "ec", text: "x" }), 400, 'Only documents can be added to this knowledge base: send kind "document" with the file\'s name as title and its text as content.', "unsupported_kind");

// EC22: /admin/updates.
refused("EC22", "withdrawing an update request when none waits", await call("DELETE", "/admin/updates/request", as("user-a")), 404, "no update request is waiting", "no_request");

// EC23: /admin/connectors.
refused("EC23", "testing Teams without the advanced-settings permission", await call("POST", "/admin/connectors/teams/test", as("user-a"), {}), 403, "testing the Teams settings needs the advanced-settings permission", "advanced");

// EC24: /admin/skill-defaults (no note is closed on a fresh install, so a trim reaches the list's own checks).
refused("EC24", "a trim naming qa", await call("POST", "/admin/skill-defaults/trim", as("user-a"), { skills: ["qa"], etag: "ec-etag" }), 400, "qa is on by default and isn't turned off here; use Disable on the Skills page", "default_skill");

// EC25: /admin/tools/shell.
refused("EC25", "shell tools off without the advanced-settings permission", await call("PUT", "/admin/tools/shell", as("user-a"), { mode: "off" }), 403, "changing shell tools needs the advanced-settings permission", "advanced");

// EC26: /admin/onboarding.
refused("EC26", "finishing setup without the advanced-settings permission", await call("POST", "/admin/onboarding/complete", as("user-a"), {}), 403, "finishing setup needs the advanced-settings permission", "advanced");

// EC27: /admin/restart. Only with no supervisor declared (the .sh unsets it): a declared one could restart the gateway.
const statusNow = await call("GET", "/admin/status", as("user-a"));
if (statusNow.status !== 200 || statusNow.json?.supervisor !== null) F("EC27", `a supervisor is declared (${statusNow.status} ${JSON.stringify(statusNow.json?.supervisor)}), so the restart isn't asked for`);
else refused("EC27", "a restart with no supervisor", await call("POST", "/admin/restart", as("user-a"), {}), 409, "no supervisor is declared for this gateway, so it can't restart itself; restart it on the gateway host (mindstone gateway restart, or the box's own service command)", "no_supervisor");

// EC28: /admin/classification. The reset route exists only with classification on: on for this row, then as it was.
const classificationBefore = JSON.parse(readFileSync(CONFIG, "utf8")).classification;
const resetPath = `/admin/classification/sessions/${"0".repeat(32)}/reset`;
editConfig((c) => { c.classification = { enabled: true }; });
try {
  refused("EC28", "a classification reset without the advanced-settings permission", await call("POST", resetPath, as("user-a"), {}), 403, "resetting a conversation's classification level needs the advanced-settings permission", "advanced");
} finally {
  editConfig((c) => { if (classificationBefore === undefined) delete c.classification; else c.classification = classificationBefore; });
}
refused("EC28", "control: classification as it was, the reset route doesn't exist", await call("POST", resetPath, as("user-a"), {}), 404, "unknown admin endpoint", "endpoint_not_found");

// EC29: /admin/conversations.
refused("EC29", "a plan for a conversation id that isn't one", await call("GET", `/admin/conversations/${"a".repeat(300)}/plan`, as("user-a")), 400, "a plan needs x-mindstone-user-id and a conversation id", "conversation_invalid");
refused("EC29", "a plan with no user id", await call("GET", "/admin/conversations/c1/plan", ADMIN), 400, "a plan needs x-mindstone-user-id and a conversation id", "user_id_required");
refused("EC29", "a conversation with no plan", await call("GET", "/admin/conversations/c1/plan", as("user-a")), 404, "no plan for that conversation", "plan_not_found");

// EC30: /admin/memory (EC4's checks on /admin/memory/settings are the admin API's, before the route's own).
refused("EC30", "a memory check without the advanced-settings permission", await call("POST", "/admin/memory/check", as("user-a"), { embeddingProvider: "ollama:nomic-embed-text" }), 403, "checking an embedding provider needs the advanced-settings permission", "advanced");

// EC31: /admin/users-agents (EC13's 405 is the generic code).
refused("EC31", "the Users' agents switch with an empty body", await call("PUT", "/admin/users-agents", as("user-a"), {}), 400, "the body must be { enabled?: true or false, maxAgentsPerUser?: a whole number from 1 to 1000 }, with at least one", "invalid_body");
refused("EC31", "the Users' agents switch without the advanced-settings permission", await call("PUT", "/admin/users-agents", as("user-a"), { enabled: true }), 403, "switching Users' agents needs the advanced-settings permission", "advanced");

// EC15: every /admin and /user error answer this run saw has a documented code.
let checked = 0;
for (const answer of seen) {
  if (answer.status < 400 || !/^\/(admin|user)(\/|$)/.test(answer.path)) continue;
  checked += 1;
  if (typeof answer.json?.code !== "string" || !DOCUMENTED.has(answer.json.code)) F("EC15", `${answer.method} ${answer.path}: ${answer.status} code ${JSON.stringify(answer.json?.code)} isn't in API_REFERENCE.md's list`);
  if (typeof answer.json?.error !== "string" && answer.json?.code !== "not_the_console") F("EC15", `${answer.method} ${answer.path}: no message: ${answer.text.slice(0, 200)}`);
}
if (checked < 40) F("EC15", `only ${checked} error answers were checked`);

if (failures.length) {
  for (const failure of failures) console.error(failure);
  process.exit(1);
}
console.log(`ok: EC1 to EC31 (${checked} error answers, each with a documented code)`);
