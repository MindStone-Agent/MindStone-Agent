// The checks of scripts/smoke-agent-removed.sh (#675). Run by that script only: it builds, makes the runtime and
// checks the ports first. This file starts the stub model and the gateway, and stops them before it ends.
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join, relative } from "node:path";

const env = process.env;
const ROOT = env.PROJECT_ROOT;
const RUNTIME = env.MINDSTONE_AGENT_RUNTIME_DIR;
const DATA = join(RUNTIME, "mindstone");
const CONFIG = join(DATA, "config.json");
const RECORD_FILE = join(DATA, "admin", "removed-agents.json");
const PERMS = join(DATA, "admin", "permissions.json");
const AUDIT = join(DATA, "admin", "audit.jsonl");
const GATEWAY_LOG = join(RUNTIME, "gateway.log");
const STUB_RECORD = join(RUNTIME, "stub.jsonl");
const RELEASE = join(RUNTIME, "release-p-after");
const SPOOL = join(DATA, "connectors", "loopback");
const INBOX = join(SPOOL, "inbox.jsonl");
const OUTBOX = join(SPOOL, "outbox.jsonl");
const GATEWAY_PORT = Number(env.AG5_GATEWAY_PORT);
const STUB_PORT = Number(env.AG5_STUB_PORT);
const BASE = `http://127.0.0.1:${GATEWAY_PORT}`;
const TOKEN = "agent-removed-smoke-token";
const ADMIN_TOKEN = "agent-removed-smoke-admin-credential";
const { generateIdentityKeys, signedHeaders } = await import(join(ROOT, "scripts", "lib", "sign-identity.mjs"));
const KEYS = generateIdentityKeys();

// --- Reporting ---
let checks = 0;
const failed = new Set();
function fail(id, message) {
  console.error(`FAIL ${id}: ${message}`);
  // A setup failure always stops the run: nothing after it would mean anything.
  if (env.AG5_CONTINUE && id !== "setup") {
    failed.add(id);
    return;
  }
  try { console.error(readFileSync(GATEWAY_LOG, "utf8").split("\n").slice(-20).join("\n")); } catch {}
  stopAll();
  process.exit(1);
}
function check(id, ok, message) {
  checks += 1;
  if (!ok) fail(id, message);
  return ok;
}

// --- Processes ---
const children = [];
function track(child) {
  children.push(child);
  appendFileSync(env.AG5_PIDS, `${child.pid}\n`);
  return child;
}
function stopAll() {
  for (const child of children) { try { child.kill("SIGKILL"); } catch {} }
}
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(test, ms = 15000, step = 100) {
  for (let waited = 0; waited < ms; waited += step) {
    if (await test()) return true;
    await sleep(step);
  }
  return Boolean(await test());
}
/** A port is free when this process can listen on it; with a range set, it must also be inside it. */
async function assertPortFree(port) {
  const lo = env.MINDSTONE_SMOKE_PORT_LO, hi = env.MINDSTONE_SMOKE_PORT_HI;
  if ((lo || hi) && !(port >= Number(lo ?? 0) && port <= Number(hi ?? 65535))) fail("setup", `port ${port} is outside ${lo}-${hi}`);
  const free = await new Promise((resolve) => {
    const server = createServer();
    server.once("error", () => resolve(false));
    server.listen(port, "127.0.0.1", () => server.close(() => resolve(true)));
  });
  if (!free) fail("setup", `port ${port} is in use`);
}

async function startStub() {
  await assertPortFree(STUB_PORT);
  writeFileSync(STUB_RECORD, "");
  const out = openSync(join(RUNTIME, "stub.log"), "a");
  track(spawn(process.execPath, [join(ROOT, "scripts", "stub-openai-tool-turns.mjs")], {
    env: { ...env, STUB_OPENAI_PORT: String(STUB_PORT), STUB_OPENAI_RECORD: STUB_RECORD, STUB_OPENAI_RELEASE_FILE: RELEASE },
    stdio: ["ignore", out, out],
  }));
  if (!(await waitFor(() => readFileSync(join(RUNTIME, "stub.log"), "utf8").includes("port")))) fail("setup", "the stub model did not start");
}

let gateway;
async function startGateway() {
  await assertPortFree(GATEWAY_PORT);
  const out = openSync(GATEWAY_LOG, "a");
  gateway = track(spawn(join(ROOT, "scripts", "start-gateway.sh"), [], {
    cwd: ROOT,
    env: { HOME: env.HOME, PATH: env.PATH, MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, MINDSTONE_AGENT_GATEWAY_PORT: String(GATEWAY_PORT), AG5_SMOKE_TOKEN: TOKEN, AG5_SMOKE_ADMIN: ADMIN_TOKEN },
    stdio: ["ignore", out, out],
  }));
  const up = await waitFor(async () => {
    try { return (await fetch(`${BASE}/health`)).ok; } catch { return false; }
  }, 30000, 250);
  if (!up) fail("setup", "the gateway did not start");
  // A request signature dated within 2 s of the gateway's start is refused as from before a restart (#394).
  await sleep(3000);
}
async function stopGateway() {
  gateway.kill("SIGKILL");
  if (!(await waitFor(async () => {
    try { await fetch(`${BASE}/health`); return false; } catch { return true; }
  }))) fail("setup", "the gateway did not stop");
  await sleep(200);
}

// --- Requests ---
/**
 * One request. `as`: "admin" or "user" (a Console identity, signed as the Console signs; `user` is the user id, and
 * `noUser` leaves it out), or "direct" (the service token only, no identity: the owner's own client). Admin routes also
 * get the admin credential.
 */
async function call(method, target, { body, as = "admin", user, conv, ifMatch, noUser } = {}) {
  const text = body === undefined ? undefined : JSON.stringify(body);
  const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
  if (target.startsWith("/admin")) headers["x-mindstone-admin-token"] = ADMIN_TOKEN;
  if (ifMatch) headers["if-match"] = ifMatch;
  if (as !== "direct") {
    const identity = { "x-mindstone-user-role": as };
    if (!noUser) identity["x-mindstone-user-id"] = user ?? (as === "admin" ? "smoke-admin" : "smoke-user");
    if (conv) identity["x-mindstone-conversation-id"] = conv;
    const path = target.split("?")[0];
    const scope = path === "/v1/chat/completions" || path === "/v1/responses" || path === "/v1/models" ? { scope: "chat", model: body?.model ?? null } : { scope: "request", method, target, body: text ?? null };
    Object.assign(headers, signedHeaders({ privateKey: KEYS.privateKey, headers: identity, ...scope }));
  }
  const response = await fetch(`${BASE}${target}`, { method, headers, body: text });
  const raw = await response.text();
  let json;
  try { json = JSON.parse(raw); } catch {}
  return { status: response.status, headers: response.headers, raw, json };
}
/** A Console chat turn (one user message). */
function chat(model, content, options = {}) {
  return call("POST", "/v1/chat/completions", { ...options, body: { model, messages: [{ role: "user", content }], ...(options.stream ? { stream: true } : {}) } });
}
/** The assistant's text of a chat completions answer, streamed or not. */
// A User's answer for an id they can't use (#779): the plain sentence as the reply, code model_not_found, nothing asked.
const USER_UNAVAILABLE = "That agent isn't available to you.";
const userRefused = (answer) => answer.status === 200 && replyText(answer) === USER_UNAVAILABLE && answer.json?.mindstone?.code === "model_not_found";
function replyText(answer) {
  if (answer.json) return answer.json.choices?.[0]?.message?.content;
  return answer.raw.split("\n").filter((line) => line.startsWith("data: ") && line !== "data: [DONE]")
    .map((line) => { try { return JSON.parse(line.slice(6)).choices?.[0]?.delta?.content ?? ""; } catch { return ""; } }).join("");
}

// --- What is stored, what the model saw, what the log says ---
function filesUnder(dir) {
  if (!existsSync(dir)) return [];
  const out = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...filesUnder(path));
    else if (entry.isFile()) out.push(path);
  }
  return out;
}
/** Every transcript and Pi session file, by path, with its hash. */
function snapshot() {
  const files = new Map();
  for (const dir of [join(DATA, "transcripts"), join(RUNTIME, "pi-sessions"), join(RUNTIME, "pi-agent", "sessions")]) {
    for (const file of filesUnder(dir)) files.set(relative(RUNTIME, file), createHash("sha256").update(readFileSync(file)).digest("hex"));
  }
  return files;
}
function snapshotChange(before, after) {
  const changed = [];
  for (const [path, hash] of after) if (before.get(path) !== hash) changed.push(before.has(path) ? `changed ${path}` : `new ${path}`);
  for (const path of before.keys()) if (!after.has(path)) changed.push(`gone ${path}`);
  return changed;
}
const stubRequests = () => (existsSync(STUB_RECORD) ? readFileSync(STUB_RECORD, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((entry) => "step" in entry) : []);
const logText = () => (existsSync(GATEWAY_LOG) ? readFileSync(GATEWAY_LOG, "utf8") : "");
const count = (text, part) => text.split(part).length - 1;
const refusalLine = (surface, id) => `[mindstone] agent_removed: a ${surface} turn named a removed agent (${id}) and was refused; nothing was stored.`;

/** The state before a request that must store nothing and ask no model. */
function mark() {
  return { files: snapshot(), stub: stubRequests().length, log: logText().length };
}
/** Nothing stored and no model asked since the mark (failing `id`), and exactly one refusal log line for it (T11). */
async function nothingStored(id, before, what, surface, agentId) {
  await sleep(300);
  const changes = snapshotChange(before.files, snapshot());
  check(id, changes.length === 0, `${what}: something was stored: ${changes.slice(0, 4).join("; ")}`);
  check(id, stubRequests().length === before.stub, `${what}: a model was asked (${stubRequests().length - before.stub} request(s))`);
  if (surface) {
    const lines = count(logText().slice(before.log), refusalLine(surface, agentId));
    check("T11", lines === 1, `${what}: ${lines} log line(s) "${refusalLine(surface, agentId)}", not 1`);
  }
}

const TEXT = (name) => `${name} was removed. Start a new chat with another agent.`;

// --- Config and fixtures ---
function editConfig(edit) {
  const c = JSON.parse(readFileSync(CONFIG, "utf8"));
  edit(c);
  writeFileSync(CONFIG, `${JSON.stringify(c, null, 2)}\n`);
}
const grant = () => writeFileSync(PERMS, JSON.stringify({ advancedSettings: true, grantedBy: "smoke", grantedAt: new Date().toISOString(), expiresAt: new Date(Date.now() + 3600000).toISOString() }));
const ungrant = () => writeFileSync(PERMS, '{"advancedSettings":false}\n');
async function etag(id) {
  const list = await call("GET", "/admin/agents");
  return list.json?.agents?.find((agent) => agent.id === id)?.etag;
}
async function createAgent(name, access) {
  if (access === "everyone") grant();
  const made = await call("POST", "/admin/agents", { body: { name, purpose: "Takes on tasks.", model: "stub/m1", identity: { mode: "starter", text: `You are ${name}.` }, ...(access ? { access } : {}) } });
  ungrant();
  if (made.status !== 201) fail("setup", `making ${name} answered ${made.status}: ${made.raw.slice(0, 300)}`);
  return made.json.agent.id;
}
async function removeAgent(id) {
  const removed = await call("DELETE", `/admin/agents/${id}`, { ifMatch: await etag(id) });
  if (removed.status !== 200) fail("setup", `removing ${id} answered ${removed.status}: ${removed.raw.slice(0, 300)}`);
}
const readRecord = () => JSON.parse(readFileSync(RECORD_FILE, "utf8"));

mkdirSync(join(DATA, "admin"), { recursive: true });
await startStub();
{
  const { upsertIsolatedProvider } = await import(join(ROOT, "packages", "mindstone-core", "dist", "index.js"));
  const result = upsertIsolatedProvider(join(RUNTIME, "pi-agent"), "stub", { baseUrl: `http://127.0.0.1:${STUB_PORT}/v1`, api: "openai-completions", apiKey: "stub-synthetic-key", models: [{ id: "m1" }] }, { replace: true });
  if (!result.wrote) fail("setup", `the stub provider was not registered: ${result.error}`);
}
editConfig((c) => {
  c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "AG5_SMOKE_TOKEN" }, admin: { tokenEnv: "AG5_SMOKE_ADMIN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } }, consoleIdentity: { publicKeys: [KEYS.publicKey] } };
  c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", nonOwnerAgents: ["default"], pi: { agentDir: join(RUNTIME, "pi-agent"), noContextFiles: true } };
  c.memory = { ...(c.memory ?? {}), autoRecall: false };
  c.onboarding = { identity: { mode: "defer", candidateName: "Ada", selectedAt: "2026-12-18T00:00:00.000Z" } };
  delete c.multiUser;
  c.agents = { default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/m1" } };
  c.channels = { loopback: { enabled: true, allowedSenders: ["owner", "alice"], ownerSenders: ["owner"], pollMs: 100 } };
});
ungrant();
await startGateway();

// --- T8a: before any removal there is no record, and an id not removed gets the answer it always gets (#779) ---
{
  check("T8a", !existsSync(RECORD_FILE), "the record of removed agents exists before any removal");
  const before = stubRequests().length;
  const user = await chat("mindstone/never-was", "hello from a user", { as: "user", conv: "c-never-user" });
  check("T8a", userRefused(user) && stubRequests().length === before, `a User's mindstone/never-was was not refused with "${USER_UNAVAILABLE}" and no model call: ${user.status} ${user.raw.slice(0, 200)}`);
  const owner = await chat("mindstone/never-was", "hello from the owner", { as: "direct" });
  check("T8a", owner.status === 404 && owner.json?.error?.code === "model_not_found", `an owner's mindstone/never-was was not 404 model_not_found: ${owner.status} ${owner.raw.slice(0, 200)}`);
  check("T8a", !logText().includes("the record of removed agents (admin/removed-agents.json) can't be read"), "a missing record was logged as one that can't be read");
}

// --- Fixtures: Victim (Everyone), Hidden Ledger (Admins only), Title; each used once, then removed ---
const VICTIM = await createAgent("Victim", "everyone");
const HIDDEN = await createAgent("Hidden Ledger");
const TITLE = await createAgent("Title");
check("setup", VICTIM === "victim" && HIDDEN === "hidden-ledger" && TITLE === "title", `unexpected ids: ${VICTIM}, ${HIDDEN}, ${TITLE}`);
{
  const before = stubRequests().length;
  const admin = await chat("mindstone/victim", "hello victim", { conv: "c-victim-admin" });
  const user = await chat("mindstone/victim", "hello victim", { as: "user", conv: "c-victim-user" });
  if (admin.status !== 200 || user.status !== 200 || stubRequests().length !== before + 2) fail("setup", `Victim did not answer before its removal: ${admin.status} ${user.status}`);
}
await removeAgent(VICTIM);
await removeAgent(HIDDEN);
await removeAgent(TITLE);
{
  const record = readRecord();
  const entry = (id) => record.find((item) => item.id === id);
  check("T1b", entry(VICTIM)?.usersCouldAsk === true && entry(VICTIM)?.name === "Victim", `Victim's entry is not { name: "Victim", usersCouldAsk: true }: ${JSON.stringify(entry(VICTIM))}`);
  check("T1f", entry(HIDDEN)?.usersCouldAsk === false && entry(HIDDEN)?.name === "Hidden Ledger", `Hidden Ledger's entry is not { usersCouldAsk: false }: ${JSON.stringify(entry(HIDDEN))}`);
}

// --- T1: the Console's chat ---
{
  let before = mark();
  const plain = await chat("mindstone/victim", "are you there?", { conv: "c-victim-admin" });
  check("T1", plain.status === 200 && plain.json?.mindstone?.code === "agent_removed" && plain.json?.mindstone?.persisted === false, `an Admin's Console request for a removed agent: ${plain.status} ${plain.raw.slice(0, 300)}`);
  check("T12", replyText(plain) === TEXT("Victim"), `the Console's reply is not the named text: ${JSON.stringify(replyText(plain))}`);
  await nothingStored("T1", before, "the Admin's Console request", "openai-chat-completions", VICTIM);

  before = mark();
  const streamed = await chat("mindstone/victim", "are you there?", { conv: "c-victim-admin", stream: true });
  check("T1", streamed.status === 200 && (streamed.headers.get("content-type") ?? "").includes("text/event-stream"), `a streamed Console request did not get a stream: ${streamed.status} ${streamed.headers.get("content-type")} ${streamed.raw.slice(0, 200)}`);
  check("T12", replyText(streamed) === TEXT("Victim"), `the streamed reply is not the named text: ${JSON.stringify(replyText(streamed))}`);
  await nothingStored("T1", before, "the Admin's streamed Console request", "openai-chat-completions", VICTIM);

  // T1b (a): a User, for an agent Users could use.
  before = mark();
  const user = await chat("mindstone/victim", "are you there?", { as: "user", conv: "c-victim-user" });
  check("T1b", user.status === 200 && replyText(user) === TEXT("Victim") && user.json?.mindstone?.code === "agent_removed", `a User's request for a removed agent Users could use: ${user.status} ${user.raw.slice(0, 300)}`);
  await nothingStored("T1b", before, "the User's Console request", "openai-chat-completions", VICTIM);

  // T1c: a direct caller (the service token, no role header).
  before = mark();
  const direct = await chat("mindstone/victim", "are you there?", { as: "direct" });
  check("T1c", direct.status === 410 && direct.json?.error?.code === "agent_removed" && direct.json?.error?.type === "invalid_request_error" && direct.headers.get("x-should-retry") === "false", `a direct caller's request for a removed agent: ${direct.status} ${direct.raw.slice(0, 300)}`);
  check("T12", direct.json?.error?.message === TEXT("Victim"), `the direct caller's message is not the named text: ${direct.raw.slice(0, 200)}`);
  await nothingStored("T1c", before, "the direct caller's request", "openai-chat-completions", VICTIM);

  // T1d: the owner's own client naming the agent in metadata.agentId (unsigned, so it is kept), with another model.
  before = mark();
  const byMetadata = await call("POST", "/v1/chat/completions", { as: "direct", body: { model: "mindstone/default", messages: [{ role: "user", content: "are you there?" }], metadata: { agentId: VICTIM } } });
  check("T1d", byMetadata.status === 410 && byMetadata.json?.error?.code === "agent_removed" && byMetadata.json?.error?.message === TEXT("Victim"), `an owner's request naming a removed agent in metadata.agentId: ${byMetadata.status} ${byMetadata.raw.slice(0, 300)}`);
  await nothingStored("T1d", before, "the owner's metadata.agentId request", "openai-chat-completions", VICTIM);

  // T1e: a User's request that fails its own identity check (no user id) gets that answer, not the notice.
  const noUser = await chat("mindstone/victim", "are you there?", { as: "user", noUser: true });
  check("T1e", noUser.status === 400 && noUser.json?.error?.code === "missing_user" && !noUser.raw.includes("was removed"), `a User's request with no user id: ${noUser.status} ${noUser.raw.slice(0, 300)}`);

  // T1f (b): a User, for an agent only Admins could use, and for an entry recorded before usersCouldAsk (written by
  // hand here): refused as any id the User can't use is (#779), and the name is nowhere the User or the log has.
  const record = readRecord();
  record.push({ id: "legacy-agent", name: "Legacy Keeper", removedAt: "2026-12-01T00:00:00.000Z" });
  writeFileSync(RECORD_FILE, `${JSON.stringify(record, null, 2)}\n`);
  for (const [id, name] of [[HIDDEN, "Hidden Ledger"], ["legacy-agent", "Legacy Keeper"]]) {
    const auditBefore = existsSync(AUDIT) ? readFileSync(AUDIT, "utf8").length : 0;
    const logBefore = logText().length;
    const stubBefore = stubRequests().length;
    const hidden = await chat(`mindstone/${id}`, "are you there?", { as: "user", conv: `c-${id}-user` });
    await sleep(300);
    const seen = [hidden.raw, logText().slice(logBefore), existsSync(AUDIT) ? readFileSync(AUDIT, "utf8").slice(auditBefore) : ""].join("\n");
    check("T1f", userRefused(hidden) && stubRequests().length === stubBefore, `a User's request for ${id} was not refused with "${USER_UNAVAILABLE}" and no model call: ${hidden.status} ${hidden.raw.slice(0, 300)}`);
    check("T1f", !seen.includes(name) && !seen.includes(name.split(" ")[1]) && !seen.includes("agent_removed") && !seen.includes("was removed"), `the name of ${id}, or its removal, reached what a User sees or the log: ${seen.slice(0, 300)}`);
  }

  // T1g (c): an Admin, for the agent only Admins could use: the refusal.
  before = mark();
  const adminHidden = await chat(`mindstone/${HIDDEN}`, "are you there?", { conv: "c-hidden-admin" });
  check("T1g", adminHidden.status === 200 && adminHidden.json?.mindstone?.code === "agent_removed" && replyText(adminHidden) === TEXT("Hidden Ledger"), `an Admin's request for a removed Admins-only agent: ${adminHidden.status} ${adminHidden.raw.slice(0, 300)}`);
  await nothingStored("T1g", before, "the Admin's request for the Admins-only agent", "openai-chat-completions", HIDDEN);
}

// --- T2: POST /v1/responses, every caller 410 ---
for (const as of ["admin", "user", "direct"]) {
  const before = mark();
  const answer = await call("POST", "/v1/responses", { as, conv: `c-responses-${as}`, body: { model: "mindstone/victim", input: "are you there?" } });
  check("T2", answer.status === 410 && answer.json?.error?.code === "agent_removed" && answer.headers.get("x-should-retry") === "false", `POST /v1/responses (${as}) for a removed agent: ${answer.status} ${answer.raw.slice(0, 300)}`);
  check("T12", answer.json?.error?.message === TEXT("Victim"), `the Responses message (${as}) is not the named text: ${answer.raw.slice(0, 200)}`);
  await nothingStored("T2", before, `POST /v1/responses (${as})`, "openai-responses", VICTIM);
}

// --- T3: POST /chat/send ---
{
  const before = mark();
  const answer = await call("POST", "/chat/send", { as: "direct", body: { agentId: VICTIM, text: "are you there?" } });
  check("T3", answer.status === 410 && answer.json?.ok === false && answer.json?.code === "agent_removed" && answer.headers.get("x-should-retry") === "false", `POST /chat/send for a removed agent: ${answer.status} ${answer.raw.slice(0, 300)}`);
  check("T12", answer.json?.error === TEXT("Victim"), `the /chat/send error is not the named text: ${answer.raw.slice(0, 200)}`);
  await nothingStored("T3", before, "POST /chat/send", "gateway-rest", VICTIM);
}

// --- T4: RPC chat.send ---
{
  const before = mark();
  const answer = await call("POST", "/rpc", { as: "direct", body: { id: 7, method: "chat.send", params: { agentId: VICTIM, message: "are you there?" } } });
  const error = answer.json?.error;
  check("T4", answer.status === 410 && error?.code === "agent_removed" && answer.headers.get("x-should-retry") === "false", `RPC chat.send for a removed agent: ${answer.status} ${answer.raw.slice(0, 300)}`);
  check("T12", error?.message === TEXT("Victim"), `the RPC message is not the named text: ${answer.raw.slice(0, 200)}`);
  await nothingStored("T4", before, "RPC chat.send", "gateway-rpc", VICTIM);
}

// --- T5: App Engine runs, unscoped and scoped ---
for (const scope of [{}, { appId: "smoke-app", userId: "u1" }]) {
  const before = mark();
  const answer = await call("POST", `/agents/${VICTIM}/runs`, { as: "direct", body: { input: "are you there?", ...scope } });
  check("T5", answer.status === 410 && answer.json?.ok === false && answer.json?.code === "agent_removed" && answer.headers.get("x-should-retry") === "false", `an App Engine run (${JSON.stringify(scope)}) of a removed agent: ${answer.status} ${answer.raw.slice(0, 300)}`);
  check("T12", answer.json?.error === TEXT("Victim"), `the App Engine error is not the named text: ${answer.raw.slice(0, 200)}`);
  await nothingStored("T5", before, `an App Engine run ${JSON.stringify(scope)}`, "gateway-app-engine", VICTIM);
}

// --- T8a again, after a removal; T8d ids exactly; T8e a title request ---
{
  const before = stubRequests().length;
  const user = await chat("mindstone/never-was", "hello again", { as: "user", conv: "c-never-user-2" });
  check("T8a", userRefused(user) && stubRequests().length === before, `after a removal, a User's mindstone/never-was was not refused with "${USER_UNAVAILABLE}" and no model call: ${user.status} ${user.raw.slice(0, 200)}`);
  const owner = await chat("mindstone/never-was", "hello again", { as: "direct" });
  check("T8a", owner.status === 404 && owner.json?.error?.code === "model_not_found", `after a removal, an owner's mindstone/never-was was not 404 model_not_found: ${owner.status} ${owner.raw.slice(0, 200)}`);

  const folded = await chat("mindstone/VICTIM", "hello", { as: "user", conv: "c-folded" });
  check("T8d", userRefused(folded) && !folded.raw.includes("was removed"), `a User's mindstone/VICTIM was not refused as an id they can't use (#779): ${folded.status} ${folded.raw.slice(0, 200)}`);

  const title = await chat("mindstone/title", "Plan a trip to the coast", { conv: "c-title" });
  check("T8e", title.status === 200 && String(title.json?.id ?? "").startsWith("chatcmpl-title-") && !title.raw.includes("was removed"), `a title request after an agent called title was removed: ${title.status} ${title.raw.slice(0, 200)}`);
}

// --- T12b, T12c: an unsafe name and no name, at the Console's chat ---
const BAD_NAME = `Bad\u202eName\nInjected${"x".repeat(200)}`;
const BAD_SHOWN = `${BAD_NAME.replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, " ").slice(0, 60)}...`;
{
  const record = readRecord();
  record.push({ id: "badname", name: BAD_NAME, removedAt: "2026-12-01T00:00:00.000Z", usersCouldAsk: true }, { id: "noname", removedAt: "2026-12-01T00:00:00.000Z", usersCouldAsk: true });
  writeFileSync(RECORD_FILE, `${JSON.stringify(record, null, 2)}\n`);
  const bad = await chat("mindstone/badname", "hello", { conv: "c-badname" });
  const text = replyText(bad) ?? "";
  check("T12b", text === TEXT(BAD_SHOWN) && !/[\u202e\n\r]/.test(text), `an unsafe name was not bounded at the Console's chat: ${JSON.stringify(text).slice(0, 200)}`);
  const none = await chat("mindstone/noname", "hello", { conv: "c-noname" });
  check("T12c", none.status === 200 && replyText(none) === "The agent noname was removed. Start a new chat with another agent.", `an entry with no name: ${none.status} ${none.raw.slice(0, 200)}`);
}

// --- T9: an unreadable record ---
{
  const doctorBefore = await call("GET", "/admin/doctor");
  check("T9", doctorBefore.status === 200 && !doctorBefore.json?.report?.checks?.some((item) => item.id === "agents.removedRecord"), `the doctor warned about a record that reads: ${doctorBefore.raw.slice(0, 200)}`);
  const kept = readFileSync(RECORD_FILE, "utf8");
  writeFileSync(RECORD_FILE, "{ not json VICTIM-RECORD-SENTINEL");
  const logBefore = logText().length;
  let stub = stubRequests().length;
  const configured = await chat("mindstone/default", "hello default", { conv: "c-default-t9" });
  check("T9", configured.status === 200 && replyText(configured) === "STUB-TOOL-TURNS-OK" && stubRequests().length === stub + 1, `a configured agent's turn with an unreadable record: ${configured.status} ${configured.raw.slice(0, 200)}`);
  for (const n of [1, 2]) {
    stub = stubRequests().length;
    const user = await chat("mindstone/victim", `hello ${n}`, { as: "user", conv: `c-t9-user-${n}` });
    check("T9", userRefused(user) && stubRequests().length === stub, `with an unreadable record, a User's mindstone/victim was not refused as an unknown id (${n}): ${user.status} ${user.raw.slice(0, 200)}`);
  }
  await sleep(300);
  const warned = count(logText().slice(logBefore), "[mindstone] the record of removed agents (admin/removed-agents.json) can't be read: it isn't valid JSON;");
  check("T9", warned === 1, `the unreadable record was logged ${warned} time(s) over two turns, not once`);
  check("T9", !logText().includes("VICTIM-RECORD-SENTINEL"), "the log quotes the record's contents");
  const doctor = await call("GET", "/admin/doctor");
  const item = doctor.json?.report?.checks?.find((entry) => entry.id === "agents.removedRecord");
  check("T9", item?.severity === "warn" && String(item?.detail ?? "").includes("removed-agents.json") && !doctor.raw.includes("VICTIM-RECORD-SENTINEL"), `the doctor did not warn about the unreadable record by its path alone: ${JSON.stringify(item)}`);
  // A record larger than 1 MiB is read as one that can't be read, even when it is a valid list naming the agent.
  const big = [{ id: VICTIM, name: "Victim", removedAt: "2026-12-01T00:00:00.000Z", usersCouldAsk: true }];
  for (let n = 0; JSON.stringify(big).length <= 1.1 * 1024 * 1024; n += 1) big.push({ id: `filler-${n}`, name: "x".repeat(200), removedAt: "2026-12-01T00:00:00.000Z" });
  writeFileSync(RECORD_FILE, JSON.stringify(big));
  const bigLogBefore = logText().length;
  for (const n of [1, 2]) {
    const stubBig = stubRequests().length;
    const user = await chat("mindstone/victim", `hello big ${n}`, { as: "user", conv: `c-t9-big-${n}` });
    check("T9", userRefused(user) && stubRequests().length === stubBig, `with a record over 1 MiB, a User's mindstone/victim was not refused as an unknown id (${n}): ${user.status} ${user.raw.slice(0, 200)}`);
  }
  await sleep(300);
  const bigWarned = count(logText().slice(bigLogBefore), "[mindstone] the record of removed agents (admin/removed-agents.json) can't be read: it is larger than 1 MiB;");
  check("T9", bigWarned === 1, `the record over 1 MiB was logged ${bigWarned} time(s) over two turns, not once`);
  writeFileSync(RECORD_FILE, kept);
}

// --- T8b: configured wins (a raw re-add); T8c: made again on the Agents page ---
{
  grant();
  const added = await call("PATCH", "/admin/config/agents", { body: { [VICTIM]: { id: VICTIM, defaultModel: "stub/m1" } } });
  ungrant();
  if (added.status !== 200) fail("setup", `the raw re-add answered ${added.status}: ${added.raw.slice(0, 300)}`);
  check("T8b", readRecord().some((item) => item.id === VICTIM), "the raw re-add took the id out of the record, so this check proves nothing");
  const stub = stubRequests().length;
  const again = await chat("mindstone/victim", "hello again", { conv: "c-victim-readded" });
  check("T8b", again.status === 200 && replyText(again) === "STUB-TOOL-TURNS-OK" && stubRequests().length === stub + 1, `a re-added agent still listed as removed was refused: ${again.status} ${again.raw.slice(0, 200)}`);
  await removeAgent(VICTIM);
  const remade = await createAgent("Victim", "everyone");
  check("T8c", remade === VICTIM && !readRecord().some((item) => item.id === VICTIM), "making Victim again did not take it out of the record");
  const stub2 = stubRequests().length;
  const runs = await chat("mindstone/victim", "hello remade", { conv: "c-victim-remade" });
  check("T8c", runs.status === 200 && replyText(runs) === "STUB-TOOL-TURNS-OK" && stubRequests().length === stub2 + 1, `the agent made again did not run: ${runs.status} ${runs.raw.slice(0, 200)}`);
}

// --- T7: the delegate tool, for an agent removed while the asking turn runs ---
{
  const before = mark();
  const parent = chat("mindstone/default", "P-AFTER victim", { conv: "c-p-after" });
  const held = await waitFor(() => stubRequests().some((entry) => entry.trigger === "P-AFTER victim"), 30000);
  if (!held) fail("setup", "the asking turn never reached the stub model");
  const removed = await call("DELETE", `/admin/agents/${VICTIM}`, { ifMatch: await etag(VICTIM) });
  check("T7", removed.status === 200, `removing Victim while another agent's turn ran answered ${removed.status}: ${removed.raw.slice(0, 200)}`);
  writeFileSync(RELEASE, "");
  const answer = await parent;
  check("T7", answer.status === 200 && replyText(answer) === "P-AFTER-DONE", `the asking turn: ${answer.status} ${answer.raw.slice(0, 300)}`);
  const sentence = "No task was handed over: Victim (victim) was removed. Hand the task to another agent or do it yourself.";
  const results = stubRequests().filter((entry) => entry.trigger === "P-AFTER victim").flatMap((entry) => entry.toolMessages ?? []);
  check("T7", results.some((text) => text.includes(sentence)) && !results.some((text) => text.includes("did not answer")), `the tool result is not the removed-agent sentence: ${JSON.stringify(results).slice(0, 300)}`);
  check("T12", results.some((text) => text.includes("Victim (victim) was removed.")), `the delegate tool did not name the agent: ${JSON.stringify(results).slice(0, 300)}`);
  check("T7", !stubRequests().some((entry) => String(entry.trigger ?? "").startsWith("C-ECHO after")), "the removed agent's child turn asked a model");
  // Session files are named by their session key in base64url; a delegated child's key holds ":mindstone-delegate:".
  const sessionOf = (path) => { try { return Buffer.from(path.split("/").pop().replace(/\.jsonl$/, ""), "base64url").toString("utf8"); } catch { return ""; } };
  const newSessions = [...snapshot().keys()].filter((path) => !before.files.has(path)).map(sessionOf);
  check("T7", newSessions.some((key) => key.includes("c-p-after")), `control: no new session file reads as the asking conversation's, so the child check proves nothing: ${JSON.stringify(newSessions)}`);
  const childFiles = newSessions.filter((key) => key.includes(":mindstone-delegate:"));
  check("T7", childFiles.length === 0, `a child session was written: ${childFiles.join(", ")}`);
  const lines = count(logText().slice(before.log), refusalLine("delegate", VICTIM));
  check("T11", lines === 1, `the delegate refusal has ${lines} log line(s), not 1`);
}

// --- T6: a connector whose routing.defaultAgentId names a removed agent ---
async function restartWithConnectorAgent(agentId, beforeStart) {
  grant();
  const set = await call("PATCH", "/admin/config/routing", { body: { defaultAgentId: agentId } });
  ungrant();
  if (set.status !== 200) fail("setup", `setting routing.defaultAgentId to ${agentId} answered ${set.status}: ${set.raw.slice(0, 300)}`);
  await stopGateway();
  if (beforeStart) editConfig(beforeStart);
  const since = Date.now();
  await startGateway();
  const ready = await waitFor(() => {
    try {
      const status = JSON.parse(readFileSync(join(SPOOL, "status.json"), "utf8"));
      return status.state === "running" && statSync(join(SPOOL, "status.json")).mtimeMs >= since;
    } catch { return false; }
  }, 20000);
  if (!ready) fail("setup", "the loopback connector did not start again");
  await sleep(500);
}
const outboxLines = () => (existsSync(OUTBOX) ? readFileSync(OUTBOX, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
{
  await restartWithConnectorAgent(VICTIM);
  const before = mark();
  const sent = outboxLines().length;
  appendFileSync(INBOX, `${JSON.stringify({ messageId: "r1", text: "hello from the owner", senderId: "owner", chatId: "dm-owner", chatType: "direct" })}\n`);
  appendFileSync(INBOX, `${JSON.stringify({ messageId: "r2", text: "hello from alice", senderId: "alice", chatId: "dm-alice", chatType: "direct" })}\n`);
  appendFileSync(INBOX, `${JSON.stringify({ messageId: "r3", text: "ambient chatter", senderId: "alice", chatId: "group-1", chatType: "group" })}\n`);
  await waitFor(() => outboxLines().length >= sent + 2, 15000);
  await sleep(1500);
  const replies = outboxLines().slice(sent);
  const to = (id) => replies.filter((reply) => reply.inReplyToMessageId === id);
  check("T6", to("r1").length === 1 && to("r2").length === 1 && to("r3").length === 0 && replies.length === 2, `the connector's replies: ${JSON.stringify(replies).slice(0, 400)}`);
  check("T6", replies.every((reply) => reply.metadata?.toolTurn !== true), `the notice is marked as a tool turn's post: ${JSON.stringify(replies.map((reply) => reply.metadata))}`);
  check("T12", to("r1")[0]?.text === TEXT("Victim") && to("r2")[0]?.text === TEXT("Victim"), `the connector's replies are not the named text: ${JSON.stringify(replies.map((reply) => reply.text))}`);
  const changes = snapshotChange(before.files, snapshot());
  check("T6", changes.length === 0, `the connector stored something: ${changes.slice(0, 4).join("; ")}`);
  check("T6", stubRequests().length === before.stub, "the connector asked a model");
  let status = {};
  try { status = JSON.parse(readFileSync(join(SPOOL, "status.json"), "utf8")); } catch {}
  check("T6", /was removed \(victim\)/.test(String(status.lastError ?? "")), `the connector's status does not name the removal: ${JSON.stringify(status.lastError)}`);
  const lines = count(logText().slice(before.log), refusalLine("connector loopback", VICTIM));
  check("T11", lines === 2, `the connector's two refused replies have ${lines} log line(s), not 2`);

  // T6 under approval_required: no notice is sent and no draft is held, so nothing reaches the approval queue.
  await restartWithConnectorAgent(VICTIM, (c) => { c.channels.loopback.sendPolicy = "approval_required"; });
  const approvalsDir = join(DATA, "approvals");
  const approvalsState = () => filesUnder(approvalsDir).map((file) => `${relative(DATA, file)} ${createHash("sha256").update(readFileSync(file)).digest("hex")}`).sort().join("\n");
  const heldBefore = mark();
  const heldApprovals = approvalsState();
  const heldSent = outboxLines().length;
  const heldLine = `[mindstone] agent_removed: a connector loopback turn (reply not sent: approval_required) named a removed agent (${VICTIM}) and was refused; nothing was stored.`;
  appendFileSync(INBOX, `${JSON.stringify({ messageId: "r5", text: "hello while held", senderId: "owner", chatId: "dm-owner", chatType: "direct" })}\n`);
  await waitFor(() => logText().slice(heldBefore.log).includes("agent_removed: a connector loopback turn"), 15000);
  await sleep(1500);
  check("T6", outboxLines().length === heldSent, `under approval_required the connector sent a reply: ${JSON.stringify(outboxLines().slice(heldSent)).slice(0, 300)}`);
  check("T6", approvalsState() === heldApprovals, "under approval_required the approval queue changed");
  const heldChanges = snapshotChange(heldBefore.files, snapshot());
  check("T6", heldChanges.length === 0, `under approval_required the connector stored something: ${heldChanges.slice(0, 4).join("; ")}`);
  check("T6", stubRequests().length === heldBefore.stub, "under approval_required the connector asked a model");
  const heldLog = logText().slice(heldBefore.log);
  check("T6", count(heldLog, heldLine) === 1 && count(heldLog, "agent_removed: a connector") === 1, `under approval_required the log does not have exactly one line naming the hold: ${heldLog.split("\n").filter((line) => line.includes("agent_removed")).join(" | ").slice(0, 300)}`);

  // T12b at the connector: the unsafe name, bounded, on one line.
  await restartWithConnectorAgent("badname", (c) => { delete c.channels.loopback.sendPolicy; });
  const sentBad = outboxLines().length;
  appendFileSync(INBOX, `${JSON.stringify({ messageId: "r4", text: "hello again", senderId: "owner", chatId: "dm-owner", chatType: "direct" })}\n`);
  await waitFor(() => outboxLines().length >= sentBad + 1, 15000);
  const bad = outboxLines().slice(sentBad)[0]?.text ?? "";
  check("T12b", bad === TEXT(BAD_SHOWN) && !/[\u202e\n\r]/.test(bad), `an unsafe name was not bounded in the connector's reply: ${JSON.stringify(bad).slice(0, 200)}`);
}

// --- T10: the reference documents what the gateway gave ---
{
  const reference = readFileSync(join(ROOT, "docs", "gateway", "API_REFERENCE.md"), "utf8");
  const start = reference.indexOf("### Removed agents (#675)");
  const section = start >= 0 ? reference.slice(start, reference.indexOf("\n### ", start + 10)) : "";
  check("T10", section.includes("The code is `agent_removed` on every surface."), "the reference's Removed agents section does not give the code agent_removed");
  check("T10", section.includes("`<Name> was removed. Start a new chat with another agent.`"), "the reference does not give the text the gateway gives");
  check("T10", section.includes(`\`${refusalLine("<surface>", "<id>")}\``), "the reference does not give the log line the gateway writes");
}

stopAll();
if (failed.size > 0) {
  console.error(`Failed checks: ${[...failed].join(" ")}`);
  process.exit(1);
}
console.log(`PASS: the removed-agents smoke (${checks} checks)`);
