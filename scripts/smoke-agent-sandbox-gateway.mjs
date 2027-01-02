// The gateway's per-agent sandbox client (#396, S4; plan v1.2 5.1 and v2.2 2.21, 2.22), run by
// scripts/smoke-agent-sandbox-gateway.sh after `npm run build:mindstone`. Everything is the built gateway and core
// (packages/*/dist) against scripts/stub-sandbox-manager.mjs: the real manager's own server and request checks, with
// REAL exec servers (sandbox/server.mjs, per-agent mode) standing in for the agents' containers. Pi's tool factories are
// stand-ins (as in smoke-sandbox-confinement-gateway.mjs): each calls the sandbox operations the gateway gives it, so
// what is tested is the gateway's wiring of them. The container's /workspace is the exec server's SANDBOX_WORKSPACE
// here: the fetch the tools get maps one to the other for the request body only (the one translation a mount makes),
// and records what the gateway sent before the mapping.
//
// Rows (each prints "ok <ROW> <text>" or "FAIL <ROW> <text>: <detail>"; a leg that can't run here prints SKIP, never ok):
//   GW9   configuredAgentSandboxId against every entry of sandbox/control/ca-test-vector.json (computed independently).
//   VA    validateMindStoneConfig: maxRunning 1 and the ceiling (12, set for the run) accepted, 0 and 13 refused;
//         idleMinutes and userIdleMinutes 0 and 10080 accepted, -1, 10081 and 1.5 refused; with `before`, a stored 12
//         left as it was under a ceiling lowered to 8 gives no issue, and 12 changed from 4 still does.
//   NI    "per-agent mode not installed": sandboxManagerFromEnv without the URL or the token file, agentSandboxDoctor,
//         and the core doctor's line.
//   GW7   guardInbound: on an injected server every connection's local address is judged as it arrives; a real http
//         server bound to 0.0.0.0 serves loopback, closes a connection on a host address whose interface carries no
//         default route before any byte is read, and serves it when the injected surroundings name that interface.
//   DR4   gateway.inbound from injected interfaces and surroundings.
//   GW3   two configured agents' owner turns (piSessionRunnerOptions with the client installed; paths.agentId default
//         and helper) run through the real tools in their OWN exec servers with their OWN tokens; the tokens differ; A's
//         server refuses B's token (IS3's configured half, R15).
//   EG    a new credential reaches syncEgress (and perAgent lists it) before its ensure reaches the manager; perAgent
//         carries each agent's credential hash and its effective list; the tools are told the agent's own list.
//   GW5   a turn whose store is helper's, naming default everywhere else it can, uses helper's sandbox (R22).
//   LZ    building the turn sends no ensure and takes no lease (checked after a 400 ms wait); the first tool call one;
//         later calls none; all_busy fails that call with the sentence, and the next call asks again.
//   AD    an ensure answered with an address other than sbx-<id> fails the tool call and is recorded as a refusal.
//   LS    a running turn's id is in a retain's leased; after turnEnd a retain is sent without it; with shell tools Off
//         and a lease held, leased is still a subset of ids (the manager refuses anything else).
//   LM    a ca- ensure sends commandTimeoutSeconds 1800 and the host's .env limits; the tools keep the config's timeout.
//   RT    a retain at start; every configured agent's ca- id; generation +1 per retain; an ensure carries the current
//         generation; idle from idleMinutes and userIdleMinutes (defaults 0 and 30; 0 and 10080 sent as given).
//   AU    sandbox_started, sandbox_refused with its code, and a retain answer's decided idle stop as sandbox_removed.
//   AF    an audit callback that throws never fails a turn's ensure, a turn's end or a retain, and is logged; a retain
//         whose own work throws (the config loader, once) resolves, is logged, and the next retain is sent.
//   RF    a retain answered 409 stale and one that fails at the network are logged and recorded, and the next trigger
//         sends a retain the manager takes.
//   P7i   shell tools Off: a retain with no ids, nothing swept; On again: every approval and file still there.
//   P7ii  an agent removed from the config loses its files and entry; the other keeps its; a ua- entry is untouched.
//   CL6   afterConfigWrite has swept and retained when it resolves; live: PATCH /admin/config/agents on a real gateway.
//   P7iii a config that can't be read: no retain, no sweep; a lists file that can't be read: no sweep; Off (an empty set
//         on purpose) sends a retain with [], a failed read sends none.
//   P7iv  over 500 configured agents: no retain, overLimit in the state file, the doctor warns.
//   SW    an agent removed from the config file by hand (no afterConfigWrite): a client's start() sweeps its token,
//         credential and egress entry, and its retain at start keeps only the agents the file still names.
//   CL5   the Agents page's DELETE (handleAdminAgentsWrite, the gateway's own lock binding) runs the sweep and a retain
//         before it answers; live: DELETE /admin/agents/<id> on a real gateway.
//   GW8   the project agent (MINDSTONE_PROJECT_DIR and MINDSTONE_PROJECT_AGENT=default in the client's environment):
//         project:true and /workspace/project for default; helper project:false, its own folder, and its command
//         succeeds; MINDSTONE_PROJECT_DIR alone gives every turn project:false (R29).
//   ID    through installSandboxManagerClient and piSessionRunnerOptions: with routing.defaultAgentId main, a main turn
//         uses default's sandbox; MINDSTONE_PROJECT_AGENT=main, now the default agent's alias, gets no turn the project
//         (A1: every ensure sends project false, the default agent's tools still work, doctor's sandbox.project warns to
//         re-run the installer with --project-agent default); an id that isn't a configured agent gets no sandbox tools
//         (never the shared sandbox); a User store gets no per-agent sandbox.
//   DR3   the doctor sends no ensure by default and reports from the state file; with `live` it sends one, and none
//         while shell tools are Off; a sandbox doctor's client (generation 0) started is removed by the gateway's next
//         retain that doesn't keep it (and, as a control, one started from the clock is kept); the CLI's
//         `mindstone doctor` without and with --sandbox-live (run as a child the smoke awaits, so the stub keeps serving),
//         the same pin through the CLI, and --sandbox-live with shell tools Off.
//   DR2   a state file whose last ensure was refused engine_unsupported fails sandbox.agents.
//   DE    (the core doctor, S5b) sandbox.engine shows the installer's recorded verdict, accepted or refused with its
//         reason, "as recorded at install" with its time; MINDSTONE_AGENT_SANDBOXES=1 with no manager address fails
//         sandbox.manager (C3). NI also checks UP2's sandbox.agents line. S5b2: install-stack.ps1's record (class
//         unknown, refused with the untested text on Windows or C8a's line off it, the other five unknown), and with
//         MINDSTONE_INSTALLER=ps1, NI's sandbox.agents hint names install-stack.sh (C8a).
//   DR1   400 with the right token and an empty body: pass; 401: fail; nothing listening: fail; the manager's address
//         with a token file that can't be read: installed, sandbox.manager fails, gateway.inbound checked.
//   EG    (doctor) sandbox.egress passes on a version 2 egress file and fails on a version 1 file; the manager's network
//         map passes present and fails missing, not a map, a FIFO (within 5 s), a link, or over 1 MiB; its count is the
//         proxy's (an IPv4 key to a sandbox id).
//   CR    the credential and the token differ, are 0600 in folders of 0700; neither is in a log line, an audit event,
//         the state file (0600), or a body the manager got, except the token's hash and the credential as egressCredential.
//   RUN   every request the clients sent passed the manager's own checks (RF's one stale retain aside); every exec
//         server came up; no stray rejection.
//   CF    (live) a cleanup that fails after a config write (a token "file" that is a folder): the PATCH and the DELETE
//         still answer 200, the DELETE still audits agent_removed, and each failure is logged.
// A leg that prints SKIP is counted, and the PASS line says how many were skipped.
// Ports: MINDSTONE_SMOKE_PORT_BASE + 101 to + 114 (the .sh checks them free first).
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { EventEmitter } from "node:events";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createConnection } from "node:net";
import { networkInterfaces, tmpdir } from "node:os";
import { dirname, join, posix } from "node:path";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const BASE_ENV = { ...process.env };
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-agent-sandbox-gateway-"));
const RUNTIME = join(WORK, "runtime");
const DATA = join(RUNTIME, "mindstone");
mkdirSync(DATA, { recursive: true });
const PROJECT_DIR = join(WORK, "project-folder");
mkdirSync(PROJECT_DIR, { recursive: true });

// This process is the gateway for the in-process rows: its environment is the smoke's alone.
for (const name of Object.keys(process.env)) {
  if (/^(MINDSTONE_|PI_CODING_AGENT_)/.test(name) && name !== "MINDSTONE_SMOKE_PORT_BASE") delete process.env[name];
}
process.env.MINDSTONE_AGENT_RUNTIME_DIR = RUNTIME;
// The stack's egress proxy is there: the tools are told the domains, and perAgentSandboxOptions reads the agent's list.
process.env.MINDSTONE_EGRESS_ALLOW_FILE = join(WORK, "egress-allow.json");
// The host's ceiling the config validator reads (VA): 12, so both ends of the range are rows.
process.env.MINDSTONE_SANDBOX_MAX_RUNNING = "12";

const core = await import("../packages/mindstone-core/dist/index.js");
const gw = await import("../packages/mindstone-gateway/dist/index.js");
const { withAdminWriteLock, adminAgentsWriteDepsWithLock } = await import("../packages/mindstone-gateway/dist/admin-write-lock.js");
const { buildAgentViews } = await import("../packages/mindstone-gateway/dist/agents-api.js");
const { handleAdminAgentsWrite } = await import("../packages/mindstone-gateway/dist/agents-write.js");
const { configuredAgentSandboxId: contractSandboxId } = await import("../sandbox/control/contract.mjs");
const { startStubManager } = await import("./stub-sandbox-manager.mjs");

let rows = 0;
let failed = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${String(detail).replace(/\s+/g, " ").slice(0, 700)}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, typeof detail === "function" ? detail() : detail));
// Every SKIP is counted: the PASS line says how many legs didn't run, so a pass never reads as covering them.
let skipped = 0;
const skip = (row, what, why) => { skipped += 1; console.log(`SKIP ${row} ${what}: ${why}`); };
const section = async (row, fn) => {
  try { await fn(); } catch (error) { fail(row, "(the row stopped on an error)", error instanceof Error ? error.stack : String(error)); }
  remember();
};
const unhandled = [];
process.on("unhandledRejection", (reason) => { unhandled.push(reason instanceof Error ? reason.stack : String(reason)); });
setTimeout(() => { console.log("FAIL RUN the smoke took longer than 20 minutes"); process.exit(1); }, 20 * 60_000).unref();

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const sha256 = (value) => createHash("sha256").update(value).digest("hex");
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const sorted = (list) => [...list].sort();
const readText = (path) => { try { return readFileSync(path, "utf8"); } catch { return undefined; } };
const modeOf = (path) => { try { return statSync(path).mode & 0o777; } catch { return -1; } };
async function waitFor(predicate, ms = 5000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await predicate()) return true;
    await sleep(25);
  }
  return Boolean(await predicate());
}
const SECRET = /^[A-Za-z0-9_-]{43}$/;
const TOKENS = join(RUNTIME, "sandbox-tokens");
const CREDENTIALS = join(RUNTIME, "sandbox-credentials");
const STATE_FILE = join(RUNTIME, "sandbox-manager-state.json");
const readState = () => { try { return JSON.parse(readText(STATE_FILE) ?? "{}"); } catch { return {}; } };
// The manager's log lines of requests a row had refused on purpose (RF's stale retain): RUN doesn't count them.
const refusedOnPurpose = new Set();
const secretOf = (dir, id) => readText(join(dir, id))?.trim();
const filesOf = (ids) => ids.map((id) => [id, secretOf(TOKENS, id) ?? null, secretOf(CREDENTIALS, id) ?? null]);

// Every token and credential seen during the run, for CR's search.
const seen = { tokens: new Set(), credentials: new Set() };
function remember() {
  for (const [dir, set] of [[TOKENS, seen.tokens], [CREDENTIALS, seen.credentials]]) {
    let names = [];
    try { names = readdirSync(dir); } catch { /* none yet */ }
    for (const name of names) { const value = secretOf(dir, name); if (value && SECRET.test(value)) set.add(value); }
  }
}

// --- Ids: from the test vector (computed independently of the gateway's code), and the contract's own function. ---
const VECTOR = JSON.parse(readFileSync(join(ROOT, "sandbox/control/ca-test-vector.json"), "utf8"));
const vectorId = (name) => VECTOR.vectors.find((entry) => entry.configuredId === name)?.sandboxId;
const CA_DEFAULT = vectorId("default");
const CA_HELPER = vectorId("helper");
const CA_GHOST = contractSandboxId("ghost");

// --- Ports ---
const BASE = Number(process.env.MINDSTONE_SMOKE_PORT_BASE || 45800);
const P = {
  manager: BASE + 101, liveManager: BASE + 102, nothing: BASE + 103,
  exec: [BASE + 104, BASE + 105, BASE + 106, BASE + 107, BASE + 108, BASE + 109, BASE + 110, BASE + 111],
  gateway: BASE + 112, inboundClosed: BASE + 113, inboundServed: BASE + 114,
};

// --- The manager's token, the host's limits, the stub ---
const MANAGER_TOKEN = randomBytes(32).toString("hex");
const managerTokenFile = join(WORK, "manager-token");
writeFileSync(managerTokenFile, `${MANAGER_TOKEN}\n`, { mode: 0o600 });
const wrongTokenFile = join(WORK, "wrong-manager-token");
writeFileSync(wrongTokenFile, `${randomBytes(32).toString("hex")}\n`, { mode: 0o600 });
// The host's .env values (v1.2 2.6), set apart from the defaults so a default can't pass for them.
const HOST_ENV = { MINDSTONE_SANDBOX_MEMORY: "3g", MINDSTONE_SANDBOX_CPUS: "3", MINDSTONE_SANDBOX_PIDS: "600", MINDSTONE_SANDBOX_WORKSPACE_SIZE: "768m", MINDSTONE_SANDBOX_MAX_RUNNING: "16" };
const LIMITS = { memoryMb: 3072, cpus: 3, pids: 600, workspaceMb: 768, commandTimeoutSeconds: 1800 };
const MANAGER_ENV = { ...HOST_ENV, MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g", MINDSTONE_PROJECT_AGENT: "default" };
const stub = await startStubManager({ port: P.manager, tokenFile: managerTokenFile, workDir: join(WORK, "stub"), execPorts: P.exec, managerEnv: MANAGER_ENV });
const since = (mark, action, id) => stub.calls.slice(mark).filter((call) => call.action === action && (id === undefined || call.id === id));
const ensuresSince = (mark, id) => since(mark, "ensure", id);
const retainsSince = (mark) => since(mark, "retain");
async function settle() {
  let n = -1;
  for (let i = 0; i < 100 && n !== stub.calls.length; i += 1) { n = stub.calls.length; await sleep(150); }
}

// --- The config the client reads (the gateway's loader: the last good config with an error when a read fails) ---
const CONFIG_PATH = join(DATA, "config.json");
const TWO_AGENTS = () => ({ default: { id: "default" }, helper: { id: "helper" } });
const baseConfig = (over = {}) => ({
  memory: { learning: { enabled: false } },
  sandbox: { enabled: true, commandTimeoutSeconds: 120, egress: { allow: ["pypi.org"] }, ...(over.sandbox ?? {}) },
  agents: over.agents ?? TWO_AGENTS(),
});
let config;
const setConfig = (next) => { config = next; writeFileSync(CONFIG_PATH, `${JSON.stringify(next, null, 2)}\n`); return next; };
const loadConfig = () => core.loadMindStoneConfigKeepingLast(CONFIG_PATH);
const LISTS_PATH = core.sandboxEgressPath(DATA);
const LISTS = () => ({
  version: 1,
  agents: { [CA_DEFAULT]: ["registry.npmjs.org"], [CA_HELPER]: ["files.pythonhosted.org"], "ua-keepme1": ["c.example.org"] },
  owners: { "user-1": ["d.example.org"] },
});
const readLists = () => core.readSandboxEgress(DATA);
const writeLists = (lists) => { rmSync(LISTS_PATH, { force: true }); core.writeSandboxEgress(DATA, lists); };

// --- The client, as startGateway builds it, with the stub's urlFor and the smoke's records ---
const logs = [];
const audits = [];
const syncs = [];
// RF: the next `failFetches` requests a client makes fail at the network, before they leave (as undici's "fetch failed").
let failFetches = 0;
const clientFetch = (url, init) => {
  if (failFetches > 0) { failFetches -= 1; return Promise.reject(new TypeError("fetch failed (refused by the smoke before it left)")); }
  return fetch(url, init);
};
/** `over` replaces any of the inputs below (AF: an audit that throws, a config loader that throws). */
function makeClient(extraEnv = {}, over = {}) {
  const client = gw.createSandboxManagerClient({
    manager: { url: stub.url, tokenFile: managerTokenFile },
    runtimeDir: RUNTIME,
    loadConfig,
    egressLists: { read: () => core.readSandboxEgress(DATA), write: (lists) => { core.writeSandboxEgress(DATA, lists); }, lock: (fn) => withAdminWriteLock(fn) },
    env: { ...HOST_ENV, ...extraEnv },
    fetchImpl: clientFetch,
    urlFor: (id, address) => stub.urlFor(id, address),
    // The egress proxy's file would be written here: what it would get, and how many requests the manager had by then.
    syncEgress: () => {
      let entries;
      try { entries = client.perAgent(loadConfig().config); } catch (error) { entries = `perAgent threw: ${error instanceof Error ? error.message : String(error)}`; }
      syncs.push({ calls: stub.calls.length, entries });
      remember();
    },
    audit: (event) => audits.push(event),
    log: (line) => logs.push(line),
    ...over,
  });
  return client;
}
const use = (client) => { gw.installSandboxManagerClient(client); stub.resetGeneration(); return client; };

// --- Pi's tool factories (stand-ins, as in smoke-sandbox-confinement-gateway.mjs) ---
const resolveIn = (ctx, path) => (path.startsWith("/") ? path : posix.join(ctx.cwd, path));
const text = (value) => ({ content: [{ type: "text", text: value }] });
const factories = {
  createBashToolDefinition: (_cwd, { operations }) => ({
    name: "bash", description: "Bash.",
    async execute(_id, params, signal, _onUpdate, ctx) {
      const chunks = [];
      const { exitCode } = await operations.exec(params.command, ctx.cwd, { onData: (data) => chunks.push(data), signal });
      return text(`${Buffer.concat(chunks).toString("utf8")}[exit ${exitCode}]`);
    },
  }),
  createReadToolDefinition: (_cwd, { operations }) => ({
    name: "read", description: "Read.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.access(path);
      return text((await operations.readFile(path)).toString("utf8"));
    },
  }),
  createWriteToolDefinition: (_cwd, { operations }) => ({
    name: "write", description: "Write.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.mkdir(posix.dirname(path));
      await operations.writeFile(path, params.content);
      return text(`wrote ${path}`);
    },
  }),
  createEditToolDefinition: (_cwd, { operations }) => ({
    name: "edit", description: "Edit.",
    async execute(_id, params, _signal, _onUpdate, ctx) {
      const path = resolveIn(ctx, params.path);
      await operations.access(path);
      const before = (await operations.readFile(path)).toString("utf8");
      await operations.writeFile(path, before.replace(params.oldText, params.newText));
      return text(`edited ${path}`);
    },
  }),
};
const byName = (definitions) => Object.fromEntries(definitions.map((definition) => [definition.name, definition]));

// Every request the tools send to an exec server, as the gateway sent it: port, token, path, body.
const execCalls = [];
async function execFetch(url, init, label) {
  const parsed = new URL(String(url));
  const port = Number(parsed.port);
  const owner = stub.idForPort(port);
  const token = String(new Headers(init?.headers).get("authorization") ?? "").replace(/^Bearer /, "");
  let body;
  try { body = init?.body ? JSON.parse(String(init.body)) : undefined; } catch { body = undefined; }
  execCalls.push({ label, port, owner, path: parsed.pathname, token, body: body === undefined ? undefined : structuredClone(body) });
  // The container's /workspace is this exec server's SANDBOX_WORKSPACE (the stub's folder for the id).
  if (body && typeof body === "object" && owner) {
    const ws = stub.workspaceFor(owner);
    const map = (p) => (typeof p === "string" && (p === "/workspace" || p.startsWith("/workspace/")) ? ws + p.slice("/workspace".length) : p);
    if ("cwd" in body) body.cwd = map(body.cwd);
    if ("path" in body) body.path = map(body.path);
  }
  return fetch(url, { ...init, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
}

/**
 * One owner turn of an agent, as the gateway builds it: the runner's options, then the turn's tools. `paths` in extra
 * gives the turn's store as is (ID: a User store); otherwise it is resolved from the agent id, as the gateway does.
 */
function turn(agentId, sessionKey, extra = {}) {
  const { label = `${agentId}:${sessionKey}`, paths: givenPaths, ...info } = extra;
  const resolved = givenPaths ? { ok: true, paths: givenPaths } : core.tryPathsForAgent(agentId, { config });
  let options;
  let tools = {};
  let error;
  try {
    options = gw.piSessionRunnerOptions(config, "owner", false, { ...(resolved.ok ? { paths: resolved.paths } : {}), sessionKey, audience: "owner", ...info });
    if (options.sandbox) tools = byName(gw.createSandboxToolDefinitions({ factories, sandbox: options.sandbox, sessionKey, fetchImpl: (url, init) => execFetch(url, init, label) }));
  } catch (caught) {
    error = caught;
  }
  return { label, options, sandbox: options?.sandbox, tools, error, end: () => { try { options?.sandbox?.turnEnd?.(); } catch { /* at most once */ } } };
}
async function run(tool, params) {
  if (!tool) return { ok: false, text: "(the turn has no such tool)" };
  try {
    const result = await tool.execute("call", params, undefined, undefined, { cwd: "/gateway/own/cwd" });
    return { ok: true, text: result.content.map((part) => part.text).join("") };
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) };
  }
}
const accessStatus = (port, token, path) =>
  fetch(`http://127.0.0.1:${port}/v1/access`, { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, body: JSON.stringify({ path }) }).then((r) => r.status, () => 0);

// The interfaces and surroundings the inbound rule and DR4 are given.
const IFACES = [
  { name: "lo", address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", internal: true },
  { name: "eth0", address: "172.30.0.5", netmask: "255.255.0.0", family: "IPv4", internal: false },
  { name: "br-sbx", address: "10.77.0.1", netmask: "255.255.255.0", family: "IPv4", internal: false },
];
const SURROUNDINGS = { defaultRouteInterfaces: ["eth0"], inContainer: true };
const doctor = (envExtra = {}, options = {}) => gw.agentSandboxDoctor({
  env: { MINDSTONE_SANDBOX_MANAGER_URL: stub.url, MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile, MINDSTONE_SANDBOX_MAX_RUNNING: "16", ...envExtra },
  runtimeDir: RUNTIME,
  config,
  fetchImpl: fetch,
  interfaces: () => IFACES,
  surroundings: () => SURROUNDINGS,
  ...options,
});
const checkOf = (result, id) => (result && result.installed ? result.checks.find((entry) => entry.id === id) : undefined);

setConfig(baseConfig());
writeLists(LISTS());
let main = use(makeClient());
let drLines = [0, 0];

try {
  // ---------------------------------------------------------------------------------------------------------------
  // GW9: only the rule gives these values; the vector was computed apart from the gateway, and the contract asserts it.
  await section("GW9", async () => {
    check("GW9", "the test vector names default and helper", VECTOR.vectors.length >= 2 && Boolean(CA_DEFAULT) && Boolean(CA_HELPER), JSON.stringify(VECTOR.vectors));
    for (const entry of VECTOR.vectors) {
      const got = gw.configuredAgentSandboxId(entry.configuredId);
      check("GW9", `the gateway's sandbox id for ${entry.configuredId} is the vector's ${entry.sandboxId}`, got === entry.sandboxId, got);
      check("GW9", `the contract's sandbox id for ${entry.configuredId} is the vector's too`, contractSandboxId(entry.configuredId) === entry.sandboxId, contractSandboxId(entry.configuredId));
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // VA: each value at and beyond each end of its range; only the bounds as written accept exactly these.
  await section("VA", async () => {
    const refused = (sandbox, key) => core.validateMindStoneConfig({ sandbox }).filter((issue) => issue.startsWith(`sandbox.${key} `));
    for (const [value, accepted, note] of [[1, true, ""], [12, true, " (the host's ceiling)"], [0, false, ""], [13, false, " (the ceiling plus one)"]]) {
      const issues = refused({ maxRunning: value }, "maxRunning");
      check("VA", `sandbox.maxRunning ${value} is ${accepted ? "accepted" : "refused"}${note}`, (issues.length === 0) === accepted, issues.join("; ") || "no issue");
    }
    for (const key of ["idleMinutes", "userIdleMinutes"]) {
      for (const [value, accepted] of [[0, true], [10080, true], [-1, false], [10081, false], [1.5, false]]) {
        const issues = refused({ [key]: value }, key);
        check("VA", `sandbox.${key} ${value} is ${accepted ? "accepted" : "refused"}`, (issues.length === 0) === accepted, issues.join("; ") || "no issue");
      }
    }
    // A stored value the write leaves as it was is never held against it: the host's ceiling (read at each call) is
    // lowered to 8 under a stored 12. The same next config without `before` gets the issue (so the ceiling is live), and
    // 12 changed from 4 gets it too: only the comparison with `before` tells the two 12s apart.
    process.env.MINDSTONE_SANDBOX_MAX_RUNNING = "8";
    try {
      const before = { memory: { learning: { enabled: false } }, sandbox: { maxRunning: 12 } };
      const next = { memory: { learning: { enabled: true } }, sandbox: { maxRunning: 12 } };
      const sandboxIssues = (issues) => issues.filter((issue) => issue.startsWith("sandbox."));
      const kept = sandboxIssues(core.validateMindStoneConfig(next, { before }));
      const bare = sandboxIssues(core.validateMindStoneConfig(next));
      const changed = sandboxIssues(core.validateMindStoneConfig(next, { before: { ...before, sandbox: { maxRunning: 4 } } }));
      check("VA", "a write that changes only another section, with sandbox.maxRunning 12 stored and the ceiling lowered to 8, gives no sandbox issue", kept.length === 0 && bare.some((issue) => issue.startsWith("sandbox.maxRunning ")), JSON.stringify({ kept, bare }));
      check("VA", "changing sandbox.maxRunning to 12 from 4, over the ceiling of 8, still gives the issue", changed.some((issue) => issue.startsWith("sandbox.maxRunning ")), JSON.stringify(changed));
    } finally {
      process.env.MINDSTONE_SANDBOX_MAX_RUNNING = "12";
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // NI: per-agent mode comes only from the URL and a readable token file in the environment.
  await section("NI", async () => {
    const reason = (env) => { const found = gw.sandboxManagerFromEnv(env); return "reason" in found ? found.reason : `installed at ${found.url}`; };
    check("NI", "no manager URL and no token file: per-agent mode not installed", reason({}) === "per-agent mode not installed", reason({}));
    check("NI", "the manager's URL without a token file: per-agent mode not installed", reason({ MINDSTONE_SANDBOX_MANAGER_URL: stub.url }) === "per-agent mode not installed", reason({ MINDSTONE_SANDBOX_MANAGER_URL: stub.url }));
    check("NI", "a token file without the manager's URL: per-agent mode not installed", reason({ MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile }) === "per-agent mode not installed", reason({ MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile }));
    const unreadable = reason({ MINDSTONE_SANDBOX_MANAGER_URL: stub.url, MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: join(WORK, "no-such-token") });
    check("NI", "a token file that can't be read: not installed, and says why", unreadable.startsWith("per-agent mode not installed") && unreadable.includes("can't be read"), unreadable);
    check("NI", "control: the URL and a readable token file install it", reason({ MINDSTONE_SANDBOX_MANAGER_URL: stub.url, MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile }).startsWith("installed"), "");
    const notInstalled = await gw.agentSandboxDoctor({ env: {}, runtimeDir: RUNTIME, config });
    check("NI", "agentSandboxDoctor answers installed:false with the reason", notInstalled.installed === false && notInstalled.reason === "per-agent mode not installed", JSON.stringify(notInstalled));
    const report = core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, PATH: process.env.PATH ?? "" }, inContainer: false, agentSandbox: notInstalled });
    const line = report.checks.find((entry) => entry.id === "sandbox.agents");
    check("NI", "the doctor's check reads \"Per-agent sandboxes: per-agent mode not installed\"", line?.title === "Per-agent sandboxes: per-agent mode not installed" && line.severity === "info", JSON.stringify(line));
    // UP2 (S5b): the line says what installs them, and that Users' agents need them for sandboxed tools.
    check("NI", "sandbox.agents says how to install per-agent sandboxes and that Users' agents need them for sandboxed tools", line?.detail === "per-agent sandboxes give each agent's shell tools a sandbox of its own, which Users' agents need for sandboxed tools: run the installer with --agent-sandboxes. Until then the owner's turns use the stack's shared sandbox, when the install has one", JSON.stringify(line));
    // S5b2 (plan 2.24 C8a): on an install install-stack.ps1 made, the hint names install-stack.sh, which sets them up.
    const psLine = core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, PATH: process.env.PATH ?? "", MINDSTONE_INSTALLER: "ps1" }, inContainer: false, agentSandbox: notInstalled }).checks.find((entry) => entry.id === "sandbox.agents");
    check("NI", "with MINDSTONE_INSTALLER=ps1, sandbox.agents says install-stack.ps1 doesn't set them up and names install-stack.sh", psLine?.severity === "info" && psLine.detail === "per-agent sandboxes give each agent's shell tools a sandbox of its own, which Users' agents need for sandboxed tools. install-stack.ps1 doesn't set up per-agent sandboxes; on macOS and Linux install-stack.sh does (run it with --agent-sandboxes). Until then the owner's turns use the stack's shared sandbox, when the install has one", JSON.stringify(psLine));

    // DE (S5b, plan v2.2 2.24 C3 and C5): the core doctor on what install-stack.sh passed the gateway through compose.yml.
    const coreReport = (extra, agentSandbox = notInstalled) => core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, PATH: process.env.PATH ?? "", ...extra }, inContainer: false, agentSandbox }).checks;
    const RECORDED = "2027-01-01T12:34:56Z";
    const ENGINE = { MINDSTONE_ENGINE_CLASS: "native-linux", MINDSTONE_ENGINE_VERSION: "27.3.1", MINDSTONE_ENGINE_API: "1.24-1.47", MINDSTONE_ENGINE_LIMITS: "memory=true,pids=true,cpu=true,swap=true", MINDSTONE_ENGINE_SECCOMP: "builtin", MINDSTONE_ENGINE_LSM: "apparmor", MINDSTONE_ENGINE_RECORDED_AT: RECORDED };
    const engineDetail = "class native-linux; Docker 27.3.1; API 1.24-1.47; limits memory=true,pids=true,cpu=true,swap=true; seccomp builtin; LSM apparmor";
    const accepted = coreReport({ ...ENGINE, MINDSTONE_ENGINE_VERDICT: "accepted" }).filter((entry) => entry.id === "sandbox.engine");
    check("DE", "sandbox.engine shows an accepted engine \"as recorded at install\", with the time the installer recorded", accepted.length === 1 && accepted[0].severity === "info" && accepted[0].title === `The engine for per-agent sandboxes: accepted, as recorded at install, ${RECORDED}` && accepted[0].detail === engineDetail, JSON.stringify(accepted));
    const REASON = "per-agent sandboxes haven't been tested on this engine yet";
    const refused = coreReport({ ...ENGINE, MINDSTONE_ENGINE_CLASS: "vm", MINDSTONE_ENGINE_VERDICT: `refused:${REASON}` }).filter((entry) => entry.id === "sandbox.engine");
    check("DE", "sandbox.engine shows a refused engine with its reason \"as recorded at install\", with the time the installer recorded", refused.length === 1 && refused[0].severity === "info" && refused[0].title === `The engine for per-agent sandboxes: refused (${REASON}), as recorded at install, ${RECORDED}` && refused[0].detail === engineDetail.replace("class native-linux", "class vm"), JSON.stringify(refused));
    // S5b2 (plan 2.25 A1): what install-stack.ps1 records: class unknown, the verdict refused with the host's reason, the
    // time, and the other five keys cleared (shown as unknown).
    const PS1_DETAIL = "class unknown; Docker unknown; API unknown; limits unknown; seccomp unknown; LSM unknown";
    const PS1_OFF_WINDOWS = "install-stack.ps1 doesn't set up per-agent sandboxes; on macOS and Linux install-stack.sh does";
    for (const [where, reason] of [["on Windows", REASON], ["off Windows", PS1_OFF_WINDOWS]]) {
      const ps1 = coreReport({ MINDSTONE_ENGINE_CLASS: "unknown", MINDSTONE_ENGINE_VERDICT: `refused:${reason}`, MINDSTONE_ENGINE_RECORDED_AT: RECORDED }).filter((entry) => entry.id === "sandbox.engine");
      check("DE", `sandbox.engine shows install-stack.ps1's record ${where}: refused with its reason, class unknown, the other five unknown`, ps1.length === 1 && ps1[0].severity === "info" && ps1[0].title === `The engine for per-agent sandboxes: refused (${reason}), as recorded at install, ${RECORDED}` && ps1[0].detail === PS1_DETAIL, JSON.stringify(ps1));
    }
    const unrecorded = coreReport({}).filter((entry) => entry.id === "sandbox.engine");
    check("DE", "control: with no recorded verdict there is no sandbox.engine line", unrecorded.length === 0, JSON.stringify(unrecorded));
    const C3_TITLE = "Per-agent sandboxes are installed (MINDSTONE_AGENT_SANDBOXES=1), but the gateway has no sandbox manager address: the stack was started without compose.agent-sandboxes.yml, so no agent's sandbox can start";
    const started = coreReport({ MINDSTONE_AGENT_SANDBOXES: "1" }).filter((entry) => entry.id === "sandbox.manager");
    check("DE", "MINDSTONE_AGENT_SANDBOXES=1 with no manager address fails sandbox.manager (the stack started without the overlay)", started.length === 1 && started[0].severity === "fail" && started[0].title === C3_TITLE && String(started[0].detail).includes("COMPOSE_FILE in .env"), JSON.stringify(started));
    const withManager = coreReport({ MINDSTONE_AGENT_SANDBOXES: "1", MINDSTONE_SANDBOX_MANAGER_URL: stub.url }).filter((entry) => entry.id === "sandbox.manager" && entry.severity === "fail");
    const shared = coreReport({}).filter((entry) => entry.id === "sandbox.manager" && entry.severity === "fail");
    check("DE", "control: with the manager's address, or without MINDSTONE_AGENT_SANDBOXES=1, sandbox.manager doesn't fail", withManager.length === 0 && shared.length === 0, JSON.stringify({ withManager, shared }));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // GW7: the rule judges each connection's local address on arrival. Only the check in guardInbound closes the
  // non-loopback one off the default route; only the injected surroundings let the same address through.
  await section("GW7", async () => {
    const fake = new EventEmitter();
    gw.guardInbound(fake, { interfaces: () => IFACES, surroundings: () => SURROUNDINGS, log: () => {} });
    const closed = (local) => { const socket = { localAddress: local, destroyed: false, destroy() { this.destroyed = true; } }; fake.emit("connection", socket); return socket.destroyed; };
    check("GW7", "a connection on a non-loopback local address off the default route is closed on arrival", closed("10.77.0.1") === true && closed("::ffff:10.77.0.1") === true, "");
    check("GW7", "a connection on loopback (127.0.0.1, 127.9.9.9, ::1, ::ffff:127.0.0.1) is served", ["127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1"].every((a) => closed(a) === false), "");
    check("GW7", "a connection on the default-route interface's address is served", closed("172.30.0.5") === false && closed("::ffff:172.30.0.5") === false, "");
    check("GW7", "a connection with no local address is closed", closed(undefined) === true, "");

    const hostInterfaces = () => Object.entries(networkInterfaces()).flatMap(([name, entries]) => (entries ?? []).map((entry) => ({ address: entry.address, netmask: entry.netmask, family: entry.family, cidr: entry.cidr, name, internal: entry.internal })));
    const outside = hostInterfaces().find((entry) => (entry.family === "IPv4" || entry.family === 4) && !entry.internal && !/^127\./.test(entry.address));
    async function inbound(port, defaultRoutes) {
      let served = 0;
      const arrivals = [];
      const told = [];
      const server = createServer((_req, res) => { served += 1; res.end("served"); });
      gw.guardInbound(server, { interfaces: hostInterfaces, surroundings: () => ({ defaultRouteInterfaces: defaultRoutes, inContainer: false }), log: (line) => told.push(line) });
      // After the rule's own listener: what the socket was when the rule had seen it.
      server.on("connection", (socket) => arrivals.push({ local: socket.localAddress, destroyed: socket.destroyed, bytesRead: socket.bytesRead }));
      await new Promise((resolve, reject) => { server.once("error", reject); server.listen(port, "0.0.0.0", resolve); });
      return { server, served: () => served, arrivals, told };
    }
    const ask = (address, port) => new Promise((resolve) => {
      const chunks = [];
      const socket = createConnection({ host: address, port });
      const finish = (error) => { socket.destroy(); resolve({ data: Buffer.concat(chunks).toString("utf8"), error }); };
      socket.setTimeout(5000, () => finish("timeout"));
      socket.on("connect", () => socket.write("GET / HTTP/1.1\r\nHost: smoke\r\nConnection: close\r\n\r\n"));
      socket.on("data", (chunk) => chunks.push(chunk));
      socket.on("error", (error) => finish(error.code ?? String(error)));
      socket.on("close", () => finish());
    });
    const one = await inbound(P.inboundClosed, []);
    try {
      const loop = await ask("127.0.0.1", P.inboundClosed);
      check("GW7", "a real server with guardInbound serves a connection on loopback", loop.data.includes("served") && one.served() === 1, JSON.stringify(loop));
      if (outside) {
        const before = one.served();
        const arrivalsBefore = one.arrivals.length;
        const answer = await ask(outside.address, P.inboundClosed);
        // The one connection made since: as the rule left it when its listener returned.
        const arrival = one.arrivals.length === arrivalsBefore + 1 ? one.arrivals.at(-1) : undefined;
        check("GW7", `a connection on ${outside.address} (${outside.name}, no default route here) is closed before any byte is read`, !answer.data.includes("served") && one.served() === before && arrival?.destroyed === true && arrival.bytesRead === 0 && one.told.some((line) => line.includes(outside.address)), JSON.stringify({ answer, arrival, told: one.told }));
      } else {
        skip("GW7-socket", "a connection on a non-loopback host address is closed before any byte is read", "this host has no non-internal IPv4 address");
      }
    } finally {
      one.server.close();
    }
    if (outside) {
      const two = await inbound(P.inboundServed, [outside.name]);
      try {
        const answer = await ask(outside.address, P.inboundServed);
        check("GW7", `the same connection is served when the surroundings name ${outside.name} as a default-route interface`, answer.data.includes("served") && two.served() === 1, JSON.stringify(answer));
      } finally {
        two.server.close();
      }
    } else {
      skip("GW7-socket", "the same connection is served when the surroundings name its interface", "this host has no non-internal IPv4 address");
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // DR4: only the default-route interface's addresses are listed; with none, the check fails.
  await section("DR4", async () => {
    const served = [...gw.inboundAddresses(IFACES, SURROUNDINGS)];
    check("DR4", "inboundAddresses lists only the default-route interface's address", same(served, ["172.30.0.5"]), JSON.stringify(served));
    const withRoute = checkOf(await doctor(), "gateway.inbound");
    check("DR4", "gateway.inbound passes, naming loopback and 172.30.0.5 only", withRoute?.severity === "pass" && withRoute.title === "The gateway serves loopback and 172.30.0.5 only (per-agent sandbox mode)", JSON.stringify(withRoute));
    const noRoute = checkOf(await doctor({}, { surroundings: () => ({ defaultRouteInterfaces: [], inContainer: true }) }), "gateway.inbound");
    check("DR4", "with no default route anywhere, gateway.inbound fails (loopback only)", noRoute?.severity === "fail", JSON.stringify(noRoute));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // GW3, EG (sync), CR (files), AU (started): two agents' first turns on a fresh runtime. Only per-agent secrets and the
  // stub's per-id servers make each turn's calls land in its own server with its own token.
  let A;
  let B;
  await section("GW3", async () => {
    const mark = stub.calls.length;
    const syncMark = syncs.length;
    A = turn("default", "agent:default:main", { label: "gw3-a" });
    B = turn("helper", "agent:helper:main", { label: "gw3-b" });
    check("GW3", "both owner turns have the sandbox's tools", Boolean(A.tools.bash && B.tools.bash), String(A.error ?? B.error ?? "no bash tool"));
    const ra = await run(A.tools.bash, { command: "echo from-default; pwd" });
    const rb = await run(B.tools.bash, { command: "echo from-helper; pwd" });
    const tokA = secretOf(TOKENS, CA_DEFAULT);
    const tokB = secretOf(TOKENS, CA_HELPER);
    const execA = stub.execFor(CA_DEFAULT);
    const execB = stub.execFor(CA_HELPER);
    const folder = (key) => posix.basename(gw.sandboxWorkdirForSession(key));
    check("GW3", "default's command ran and succeeded in default's own exec server", ra.ok && ra.text.includes("from-default") && ra.text.endsWith("[exit 0]") && Boolean(execA) && ra.text.includes(join(realpathSync(execA.workspace), folder("agent:default:main"))), ra.text);
    check("GW3", "helper's command ran and succeeded in helper's own exec server", rb.ok && rb.text.includes("from-helper") && rb.text.endsWith("[exit 0]") && Boolean(execB) && rb.text.includes(join(realpathSync(execB.workspace), folder("agent:helper:main"))), rb.text);
    check("GW3", "the two agents' tokens differ", Boolean(tokA && tokB) && tokA !== tokB, `${tokA ? "a token" : "none"} / ${tokB ? "a token" : "none"}`);
    const callsA = execCalls.filter((call) => call.label === "gw3-a");
    const callsB = execCalls.filter((call) => call.label === "gw3-b");
    check("GW3", "every call of default's turn went to default's exec server with default's token", callsA.length > 0 && callsA.every((call) => call.owner === CA_DEFAULT && call.token === tokA), JSON.stringify(callsA.map((c) => [c.owner, c.path, c.token === tokA])));
    check("GW3", "every call of helper's turn went to helper's exec server with helper's token", callsB.length > 0 && callsB.every((call) => call.owner === CA_HELPER && call.token === tokB), JSON.stringify(callsB.map((c) => [c.owner, c.path, c.token === tokB])));
    check("GW3", "the two agents' endpoints differ (IS3's configured half)", Boolean(execA && execB) && execA.port !== execB.port, JSON.stringify([execA?.port, execB?.port]));
    const ensA = ensuresSince(mark, CA_DEFAULT)[0];
    const ensB = ensuresSince(mark, CA_HELPER)[0];
    check("GW3", "each ensure carries its own token's SHA-256 (never the token)", Boolean(ensA && ensB && tokA && tokB) && ensA.body.tokenSha256 === sha256(tokA) && ensB.body.tokenSha256 === sha256(tokB), "");
    if (execA && tokA && tokB) {
      check("GW3", "default's exec server refuses helper's token (401)", (await accessStatus(execA.port, tokB, execA.workspace)) === 401, "");
      check("GW3", "control: default's exec server takes default's token", (await accessStatus(execA.port, tokA, execA.workspace)) === 204, "");
    } else {
      fail("GW3", "default's exec server refuses helper's token (401)", "no exec server or token for default or helper");
    }
    // EG: the credential, new here, reached the egress proxy's file before its ensure reached the manager.
    for (const [id, ensure] of [[CA_DEFAULT, ensA], [CA_HELPER, ensB]]) {
      const credential = secretOf(CREDENTIALS, id);
      const sync = syncs.slice(syncMark).find((entry) => Array.isArray(entry.entries) && entry.entries.some((e) => e.id === id));
      check("EG", `a new credential (${id === CA_DEFAULT ? "default" : "helper"}) is synced to the egress proxy before its ensure reaches the manager`, Boolean(sync && ensure && credential) && sync.calls < ensure.n && sync.entries.find((e) => e.id === id)?.credentialSha256 === sha256(credential), JSON.stringify({ sync: sync?.calls, ensure: ensure?.n }));
    }
    check("EG", "the tools are told the agent's own egress list (the install list plus its own, not another agent's)", Boolean(B.tools.bash) && B.tools.bash.description.includes("now: pypi.org, files.pythonhosted.org") && !B.tools.bash.description.includes("registry.npmjs.org"), B.tools.bash?.description);
    check("AU", "an ensure answered started:true is audited sandbox_started, for each agent", audits.some((e) => e.action === "sandbox_started" && e.id === CA_DEFAULT) && audits.some((e) => e.action === "sandbox_started" && e.id === CA_HELPER), JSON.stringify(audits));
    // LM: from these ensures, the host's limits and the 1800 s a configured agent's sandbox keeps.
    check("LM", "a configured agent's ensure sends commandTimeoutSeconds 1800 and the host's .env limits", Boolean(ensA && ensB) && same(ensA.body.limits, LIMITS) && same(ensB.body.limits, LIMITS), JSON.stringify([ensA?.body.limits, ensB?.body.limits]));
    check("LM", "the tools keep the config's own command timeout (sandbox.commandTimeoutSeconds 120)", A.sandbox?.commandTimeoutSeconds === 120 && B.sandbox?.commandTimeoutSeconds === 120, JSON.stringify([A.sandbox?.commandTimeoutSeconds, B.sandbox?.commandTimeoutSeconds]));
    A.end();
    B.end();
    await settle();
  });

  // ---------------------------------------------------------------------------------------------------------------
  // GW5: the turn carries default's name in its session key, its info and its metadata; only the store picks the id.
  await section("GW5", async () => {
    const mark = stub.calls.length;
    const T = turn("helper", "agent:default:main", { label: "gw5", agentId: "default", metadata: { agentId: "default", sandboxId: CA_DEFAULT } });
    const result = await run(T.tools.bash, { command: "echo gw5" });
    const calls = execCalls.filter((call) => call.label === "gw5");
    check("GW5", "a turn whose store is helper's ensures helper's sandbox only", ensuresSince(mark).length === 1 && ensuresSince(mark, CA_HELPER).length === 1, JSON.stringify(ensuresSince(mark).map((c) => c.id)));
    check("GW5", "and runs in helper's exec server with helper's token", result.ok && calls.length > 0 && calls.every((call) => call.owner === CA_HELPER && call.token === secretOf(TOKENS, CA_HELPER)), result.text);
    T.end();
    await settle();
  });

  // ---------------------------------------------------------------------------------------------------------------
  // LZ: only the lazy resolve in createSandboxOperations (and the failure not being kept) gives these counts.
  await section("LZ", async () => {
    const mark = stub.calls.length;
    const L = turn("helper", "agent:helper:lazy", { label: "lz" });
    // A start when the tools are built would have taken its lease and sent its ensure within milliseconds (helper's
    // sandbox runs; the stub answers at once). After 400 ms, only the lazy resolve in createSandboxOperations leaves no
    // ensure recorded and the id out of the state file's leased.
    await sleep(400);
    const lzLeased = readState().leased ?? [];
    check("LZ", "building the turn's options and its tools sends no ensure", Boolean(L.tools.bash) && ensuresSince(mark).length === 0 && !lzLeased.includes(CA_HELPER), `${ensuresSince(mark).length} ensures; leased ${JSON.stringify(lzLeased)}`);
    const first = await run(L.tools.bash, { command: "true" });
    check("LZ", "the first tool call sends one ensure", first.ok && ensuresSince(mark).length === 1, `${first.text}; ${ensuresSince(mark).length} ensures`);
    const second = await run(L.tools.bash, { command: "true" });
    const third = await run(L.tools.write, { path: "lazy.txt", content: "x" });
    check("LZ", "later tool calls send no ensure", second.ok && third.ok && ensuresSince(mark).length === 1, `${second.text}; ${third.text}; ${ensuresSince(mark).length} ensures`);
    L.end();
    await settle();

    const busyMark = stub.calls.length;
    const auditMark = audits.length;
    stub.knobs.busy = { running: 3, cap: 3 };
    const Z = turn("helper", "agent:helper:busy", { label: "lz-busy" });
    const refused = await run(Z.tools.bash, { command: "echo hi" });
    stub.knobs.busy = null;
    check("LZ", "a refused ensure (all_busy) fails that tool call with the sentence", !refused.ok && refused.text === "Every sandbox on this install is busy (3 running, the most allowed). Try again in a moment.", refused.text);
    check("AU", "a refused ensure is audited sandbox_refused with its code", audits.slice(auditMark).some((e) => e.action === "sandbox_refused" && e.id === CA_HELPER && e.code === "all_busy"), JSON.stringify(audits.slice(auditMark)));
    const again = await run(Z.tools.bash, { command: "echo again" });
    check("LZ", "after a refused ensure the next tool call asks again (and succeeds)", again.ok && again.text.includes("again") && ensuresSince(busyMark).length === 2, `${again.text}; ${ensuresSince(busyMark).length} ensures`);
    Z.end();
    await settle();
  });

  // ---------------------------------------------------------------------------------------------------------------
  // AD: the manager's answer names the sandbox's address, and only sbx-<id> is taken. The stub's urlFor refuses any other
  // address too, so the row reads the gateway's own outcome: its sentence, and its state file recording a refusal
  // (http_200), which only the check in ensure gives; without it the state file says "ok" and the stub's error surfaces.
  await section("AD", async () => {
    const mark = stub.calls.length;
    stub.knobs.address = "sbx-ca-00000000000000000000";
    const T = turn("helper", "agent:helper:address", { label: "ad" });
    const result = await run(T.tools.bash, { command: "echo reached" });
    stub.knobs.address = null;
    const last = readState().lastEnsure?.[CA_HELPER];
    check("AD", "an ensure answered with an address other than sbx-<id> fails the tool call, recorded as a refusal", ensuresSince(mark, CA_HELPER).length === 1 && !result.ok && result.text.startsWith("The agent's sandbox can't be started (http_200)") && last?.outcome === "http_200", JSON.stringify({ text: result.text, last }));
    const again = await run(T.tools.bash, { command: "echo reached" });
    check("AD", "control: answered with sbx-<id>, the next tool call asks again and succeeds", again.ok && again.text.includes("reached") && ensuresSince(mark, CA_HELPER).length === 2, again.text);
    T.end();
    await settle();
  });

  // ---------------------------------------------------------------------------------------------------------------
  // LS: only the lease taken before the ensure and released at turnEnd (with a retain), filtered to ids, gives these.
  await section("LS", async () => {
    const S = turn("default", "agent:default:lease", { label: "ls" });
    await run(S.tools.bash, { command: "true" });
    const mark = stub.calls.length;
    await main.retain("smoke");
    const during = retainsSince(mark).at(-1);
    check("LS", "while the turn runs, a retain lists its id in leased", Boolean(during) && during.body.leased.includes(CA_DEFAULT), JSON.stringify(during?.body));
    const endMark = stub.calls.length;
    S.end();
    await waitFor(() => retainsSince(endMark).length > 0, 5000);
    const after = retainsSince(endMark).at(-1);
    check("LS", "after turnEnd a retain is sent that no longer leases its id", Boolean(after) && !after.body.leased.includes(CA_DEFAULT), JSON.stringify(after?.body));
    await settle();

    // Off, with helper's lease held: ids is [], so leased must be [] too, or the manager refuses the retain.
    const H = turn("helper", "agent:helper:held", { label: "ls-held" });
    await run(H.tools.bash, { command: "true" });
    setConfig(baseConfig({ sandbox: { enabled: false } }));
    const offMark = stub.calls.length;
    const lineMark = stub.lines.length;
    await main.retain("smoke");
    const off = retainsSince(offMark).at(-1);
    check("LS", "with shell tools Off and a lease held, the retain sends ids [] and leased [] (leased is a subset of ids), and the manager takes it", Boolean(off) && off.body.ids.length === 0 && off.body.leased.length === 0 && off.answer?.[0] === 200, JSON.stringify({ off: off?.body, lines: stub.lines.slice(lineMark) }));
    setConfig(baseConfig());
    H.end();
    await settle();
    const subset = stub.calls.filter((call) => call.action === "retain").every((call) => call.body.leased.every((id) => call.body.ids.includes(id)));
    check("LS", "leased is a subset of ids in every retain the manager took", subset, "");
  });

  // ---------------------------------------------------------------------------------------------------------------
  // RT: a client just made, started; only the rules for ids, generation and idle give these bodies.
  await section("RT", async () => {
    const fresh = use(makeClient());
    const mark = stub.calls.length;
    fresh.start();
    const started = await waitFor(() => retainsSince(mark).length > 0, 5000);
    fresh.stop();
    main = fresh;
    const first = retainsSince(mark)[0];
    check("RT", "the client sends a retain at start", started && Boolean(first), "");
    check("RT", "the retain keeps every configured agent's ca- id while shell tools are in the sandbox", same(first?.body.ids, sorted([CA_DEFAULT, CA_HELPER])), JSON.stringify(first?.body.ids));
    check("RT", "idle defaults to configured 0 (never) and users 30", same(first?.body.idle, { configured: 0, users: 30 }), JSON.stringify(first?.body.idle));
    const mark2 = stub.calls.length;
    await main.retain("smoke");
    const second = retainsSince(mark2).at(-1);
    check("RT", "each retain's generation is the last one's plus one", Boolean(first && second) && second.body.generation === first.body.generation + 1, JSON.stringify([first?.body.generation, second?.body.generation]));
    const mark3 = stub.calls.length;
    await main.ensure(CA_HELPER).catch(() => undefined);
    const ensure = ensuresSince(mark3, CA_HELPER)[0];
    check("RT", "an ensure carries the current generation (the last retain's)", Boolean(ensure && second) && ensure.body.generation === second.body.generation, JSON.stringify([ensure?.body.generation, second?.body.generation]));
    for (const [idleMinutes, userIdleMinutes, want, what] of [
      [10080, 0, { configured: 10080, users: 0 }, "idleMinutes 10080 is sent as 10080, userIdleMinutes 0 as 0"],
      [0, 10080, { configured: 0, users: 10080 }, "idleMinutes 0 is sent as 0, userIdleMinutes 10080 as 10080"],
      [7, 45, { configured: 7, users: 45 }, "idleMinutes 7 and userIdleMinutes 45 are sent as given"],
      [10081, -1, { configured: 0, users: 30 }, "values out of range fall back to the defaults (0 and 30), never sent"],
    ]) {
      setConfig(baseConfig({ sandbox: { idleMinutes, userIdleMinutes } }));
      const m = stub.calls.length;
      await main.retain("smoke");
      const got = retainsSince(m).at(-1)?.body.idle;
      check("RT", `idle.configured is sandbox.idleMinutes and idle.users is sandbox.userIdleMinutes: ${what}`, same(got, want), JSON.stringify(got));
    }
    setConfig(baseConfig());
  });

  // ---------------------------------------------------------------------------------------------------------------
  // EG: perAgent is what the egress proxy gets; only the credential file's hash and the install list plus the agent's
  // own give these entries.
  await section("EG", async () => {
    const entries = main.perAgent(config);
    const want = sorted([CA_DEFAULT, CA_HELPER]).map((id) => ({
      id,
      credentialSha256: sha256(secretOf(CREDENTIALS, id) ?? ""),
      allow: id === CA_DEFAULT ? ["pypi.org", "registry.npmjs.org"] : ["pypi.org", "files.pythonhosted.org"],
    }));
    check("EG", "perAgent carries each configured agent's credential SHA-256 and its effective list (the install list plus its own)", same(entries, want), JSON.stringify(entries));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // AU: the manager's own removal, reported on a retain's answer, reaches the audit; reported once.
  await section("AU", async () => {
    stub.knobs.decided.push({ id: CA_HELPER, reason: "idle" });
    const mark = audits.length;
    await main.retain("smoke");
    check("AU", "a retain answer's decided idle stop is audited sandbox_removed with reason idle", audits.slice(mark).some((e) => e.action === "sandbox_removed" && e.id === CA_HELPER && e.reason === "idle"), JSON.stringify(audits.slice(mark)));
    const mark2 = audits.length;
    await main.retain("smoke");
    check("AU", "the next retain (nothing decided) audits no removal", !audits.slice(mark2).some((e) => e.action === "sandbox_removed" && e.reason === "idle"), JSON.stringify(audits.slice(mark2)));
    check("AU", "audit events carry the action, the id and a code or reason only", audits.length > 0 && audits.every((e) => Object.keys(e).every((key) => ["action", "id", "code", "reason"].includes(key))), JSON.stringify(audits.slice(0, 5)));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // AF: an audit entry that can't be written (a full or read-only data volume: the callback throws). Only the guard around
  // the audit call keeps a turn's ensure from failing with it (the ensure audits sandbox_started: helper's sandbox is
  // dropped first so the ensure creates it). The turn's end and a retain audit a removal the answer reports (decided),
  // so they call it too; the turn's end retain runs unawaited, so a rejection there is the RUN row's unhandledRejection.
  await section("AF", async () => {
    const auditFails = use(makeClient({}, { audit: () => { const error = new Error("the audit file can't be written"); error.code = "EROFS"; throw error; } }));
    try {
      await stub.drop(CA_HELPER);
      const logMark = logs.length;
      const mark = stub.calls.length;
      const T = turn("helper", "agent:helper:audit", { label: "af" });
      const result = await run(T.tools.bash, { command: "echo audited" });
      const started = ensuresSince(mark, CA_HELPER)[0]?.answer?.[1]?.started === true;
      check("AF", "a turn's ensure whose audit entry can't be written still succeeds, and the entry is logged as not written", started && result.ok && result.text.includes("audited") && logs.slice(logMark).some((line) => line.includes("a sandbox audit entry wasn't written (EROFS)")), JSON.stringify({ started, text: result.text, logs: logs.slice(logMark) }));
      stub.knobs.decided.push({ id: CA_GHOST, reason: "idle" });
      const endMark = stub.calls.length;
      const endLogs = logs.length;
      let threw;
      try { T.end(); } catch (error) { threw = error; }
      await waitFor(() => retainsSince(endMark).some((c) => c.answer?.[0] === 200), 5000);
      await settle();
      const endRetain = retainsSince(endMark).find((c) => c.answer?.[0] === 200 && c.answer[1].decided.some((d) => d.id === CA_GHOST));
      check("AF", "the turn's end, whose retain audits a removal that can't be written, neither throws nor rejects, and the entry is logged as not written", threw === undefined && Boolean(endRetain) && logs.slice(endLogs).some((line) => line.includes("a sandbox audit entry wasn't written (EROFS)")), JSON.stringify({ threw: String(threw ?? ""), sent: retainsSince(endMark).map((c) => c.answer), logs: logs.slice(endLogs) }));
      stub.knobs.decided.push({ id: CA_GHOST, reason: "idle" });
      const retainLogs = logs.length;
      const outcome = await auditFails.retain("smoke").then(() => "resolved", (error) => `rejected: ${error instanceof Error ? error.message : String(error)}`);
      check("AF", "a retain whose audit entry can't be written resolves, and the entry is logged as not written", outcome === "resolved" && logs.slice(retainLogs).some((line) => line.includes("a sandbox audit entry wasn't written (EROFS)")), JSON.stringify({ outcome, logs: logs.slice(retainLogs) }));

      // A retain whose own work throws (the config loader, once). Only the catch in retain's run makes it resolve and
      // log; without it, it rejects, and `retaining` keeps the rejected promise, so the next retain is never sent.
      let throwOnce = true;
      const loaderThrows = makeClient({}, { loadConfig: () => { if (throwOnce) { throwOnce = false; throw new Error("the smoke's config loader threw"); } return loadConfig(); } });
      const throwLogs = logs.length;
      const first = await loaderThrows.retain("smoke").then(() => "resolved", (error) => `rejected: ${error instanceof Error ? error.message : String(error)}`);
      const nextMark = stub.calls.length;
      const second = await Promise.race([loaderThrows.retain("smoke").then(() => "resolved", (error) => `rejected: ${error instanceof Error ? error.message : String(error)}`), sleep(10_000).then(() => "still pending")]);
      check("AF", "a retain whose work throws resolves, is logged, and the next retain is sent", first === "resolved" && logs.slice(throwLogs).some((line) => line.includes("sandbox retain (smoke) failed: the smoke's config loader threw")) && second === "resolved" && retainsSince(nextMark).some((c) => c.answer?.[0] === 200), JSON.stringify({ first, second, sent: retainsSince(nextMark).map((c) => c.answer?.[0]), logs: logs.slice(throwLogs) }));
    } finally {
      // helper's sandbox was created here with this client's generation: dropped, so main's next ensure makes its own.
      await stub.drop(CA_HELPER);
      use(main);
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // RF: the manager refuses a retain as stale (the stub is told a last generation far above main's), and a retain fails
  // at the network (the client's fetch refused before it leaves). Each is logged and recorded in the state file, and
  // the next trigger sends a retain the manager takes.
  await section("RF", async () => {
    const lineMark = stub.lines.length;
    stub.setLastGeneration(Number.MAX_SAFE_INTEGER);
    const mark = stub.calls.length;
    const logMark = logs.length;
    await main.retain("smoke");
    stub.resetGeneration();
    for (const line of stub.lines.slice(lineMark)) if (line.outcome === "stale") refusedOnPurpose.add(line);
    const stale = readState().lastRetain;
    check("RF", "a retain answered 409 stale is logged and recorded as stale", retainsSince(mark).length === 1 && refusedOnPurpose.size === 1 && stale?.outcome === "stale" && logs.slice(logMark).some((line) => line.includes("sandbox retain (smoke) refused: stale")), JSON.stringify({ sent: retainsSince(mark).length, stale, logs: logs.slice(logMark) }));
    const mark2 = stub.calls.length;
    await main.retain("smoke");
    check("RF", "after a stale answer, the next retain is sent and taken", retainsSince(mark2).length === 1 && retainsSince(mark2)[0].answer?.[0] === 200 && readState().lastRetain?.outcome === "ok", JSON.stringify(retainsSince(mark2).map((c) => c.answer)));
    failFetches = 1;
    const mark3 = stub.calls.length;
    const logMark3 = logs.length;
    await main.retain("smoke");
    const unreachable = readState().lastRetain;
    check("RF", "a retain that fails at the network is logged and recorded as unreachable", failFetches === 0 && retainsSince(mark3).length === 0 && unreachable?.outcome === "unreachable" && logs.slice(logMark3).some((line) => line.includes("sandbox retain (smoke) failed: the sandbox manager didn't answer")), JSON.stringify({ failFetches, unreachable, logs: logs.slice(logMark3) }));
    failFetches = 0;
    const mark4 = stub.calls.length;
    await main.retain("smoke");
    check("RF", "after a network failure, the next retain is sent and taken", retainsSince(mark4).length === 1 && retainsSince(mark4)[0].answer?.[0] === 200 && readState().lastRetain?.outcome === "ok", JSON.stringify(retainsSince(mark4).map((c) => c.answer)));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // P7i: Off is reversible. Only the sweep's keep set (every configured agent, whatever the setting) keeps the files.
  await section("P7i", async () => {
    setConfig(baseConfig());
    writeLists(LISTS());
    for (const id of [CA_DEFAULT, CA_HELPER]) if (!secretOf(TOKENS, id)) await main.ensure(id).catch(() => undefined);
    const before = { files: filesOf([CA_DEFAULT, CA_HELPER]), lists: readLists(), perAgent: main.perAgent(config) };
    setConfig(baseConfig({ sandbox: { enabled: false } }));
    const mark = stub.calls.length;
    await main.afterConfigWrite();
    const off = retainsSince(mark).at(-1);
    check("P7i", "shell tools Off sends a retain with no ids (the manager removes every sandbox)", Boolean(off) && off.body.ids.length === 0, JSON.stringify(off?.body));
    check("P7i", "shell tools Off: the sweep deletes no token, credential or sandbox-egress.json entry", same(filesOf([CA_DEFAULT, CA_HELPER]), before.files) && same(readLists(), before.lists), JSON.stringify({ files: filesOf([CA_DEFAULT, CA_HELPER]).map(([id, t, c]) => [id, Boolean(t), Boolean(c)]), lists: readLists() }));
    setConfig(baseConfig());
    const mark2 = stub.calls.length;
    await main.retain("smoke");
    check("P7i", "On again: the retain keeps both agents' sandboxes", same(retainsSince(mark2).at(-1)?.body.ids, sorted([CA_DEFAULT, CA_HELPER])), JSON.stringify(retainsSince(mark2).at(-1)?.body));
    const afterPerAgent = main.perAgent(config);
    check("P7i", "On again: every approval and file is still there, and perAgent lists them with the same credential hashes", before.perAgent.length === 2 && same(filesOf([CA_DEFAULT, CA_HELPER]), before.files) && same(readLists(), before.lists) && same(afterPerAgent, before.perAgent), JSON.stringify(afterPerAgent));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // P7ii and CL6 (in process): helper removed from the config. Only the sweep's ca- filter against the keep set deletes
  // exactly helper's; only afterConfigWrite awaiting both makes them done when it resolves.
  await section("P7ii", async () => {
    const uaToken = join(TOKENS, "ua-keepme1");
    writeFileSync(uaToken, `${randomBytes(32).toString("base64url")}\n`, { mode: 0o600 });
    const listsBefore = readLists();
    const defaultBefore = filesOf([CA_DEFAULT]);
    setConfig(baseConfig({ agents: { default: { id: "default" } } }));
    const mark = stub.calls.length;
    await main.afterConfigWrite();
    // Read at once, before anything else runs.
    const now = { files: filesOf([CA_HELPER, CA_DEFAULT]), lists: readLists(), retains: retainsSince(mark).map((c) => c.body), ua: existsSync(uaToken) };
    check("CL6", "afterConfigWrite has sent its retain (without helper's id) when it resolves", now.retains.length >= 1 && same(now.retains.at(-1).ids, [CA_DEFAULT]), JSON.stringify(now.retains));
    check("CL6", "afterConfigWrite has swept helper's token, credential and egress entry when it resolves", now.files[0][1] === null && now.files[0][2] === null && !Object.hasOwn(now.lists.agents, CA_HELPER), JSON.stringify(now.files.map(([id, t, c]) => [id, Boolean(t), Boolean(c)])));
    check("P7ii", "an agent removed from the config loses its token, credential and sandbox-egress.json entry", now.files[0][1] === null && now.files[0][2] === null && !Object.hasOwn(now.lists.agents, CA_HELPER), "");
    check("P7ii", "the other agent keeps its token, credential and entry", same([now.files[1]], defaultBefore) && same(now.lists.agents[CA_DEFAULT], listsBefore.agents[CA_DEFAULT]), "");
    check("P7ii", "a ua- entry in sandbox-egress.json is never touched (nor a ua- token file, nor the owners' lists)", same(now.lists.agents["ua-keepme1"], ["c.example.org"]) && same(now.lists.owners, listsBefore.owners) && now.ua, JSON.stringify(now.lists));
    rmSync(uaToken, { force: true });
  });

  // ---------------------------------------------------------------------------------------------------------------
  // P7iii: a gone agent's files (ghost) that any sweep built from a read would delete; only the read-failure rules keep them.
  await section("P7iii", async () => {
    setConfig(baseConfig());
    writeLists(LISTS());
    const ghost = () => existsSync(join(TOKENS, CA_GHOST)) && existsSync(join(CREDENTIALS, CA_GHOST));
    writeFileSync(join(TOKENS, CA_GHOST), `${randomBytes(32).toString("base64url")}\n`, { mode: 0o600 });
    writeFileSync(join(CREDENTIALS, CA_GHOST), `${randomBytes(32).toString("base64url")}\n`, { mode: 0o600 });
    // (a) the config can't be read: the loader keeps the last good config and reports the error.
    writeFileSync(CONFIG_PATH, "{ this is not json");
    const failedRead = loadConfig();
    const mark = stub.calls.length;
    await main.retain("smoke");
    check("P7iii", "a config that can't be read sends no retain", Boolean(failedRead.error) && retainsSince(mark).length === 0, JSON.stringify({ error: failedRead.error, sent: retainsSince(mark).length }));
    const swept = await main.sweep();
    check("P7iii", "a config that can't be read sweeps nothing", ghost() && swept.length === 0, JSON.stringify(swept));
    // (b) the config reads, the lists file doesn't.
    setConfig(baseConfig());
    const listsText = readText(LISTS_PATH);
    writeFileSync(LISTS_PATH, "{ not json either");
    const swept2 = await main.sweep();
    check("P7iii", "a lists file that can't be read sweeps nothing", ghost() && swept2.length === 0, JSON.stringify(swept2));
    rmSync(LISTS_PATH, { force: true });
    writeFileSync(LISTS_PATH, listsText ?? "", { mode: 0o600 });
    const swept3 = await main.sweep();
    check("P7iii", "control: with both readable, the sweep removes the gone agent's files", !ghost() && swept3.includes(CA_GHOST), JSON.stringify(swept3));
    // (c) an empty set on purpose against a failed read.
    setConfig(baseConfig({ sandbox: { enabled: false } }));
    const offMark = stub.calls.length;
    await main.retain("smoke");
    const offSent = retainsSince(offMark);
    writeFileSync(CONFIG_PATH, "{ not json again");
    const failMark = stub.calls.length;
    await main.retain("smoke");
    const failSent = retainsSince(failMark);
    check("P7iii", "an empty set on purpose (shell tools Off) sends a retain with [], and a failed read sends none", offSent.length === 1 && offSent[0].body.ids.length === 0 && failSent.length === 0, JSON.stringify({ off: offSent.map((c) => c.body.ids), failed: failSent.length }));
    setConfig(baseConfig());
    await main.retain("smoke");
  });

  // ---------------------------------------------------------------------------------------------------------------
  // P7iv: 501 live ids. Only the over-500 rule sends nothing (a truncated set would be taken by the manager).
  await section("P7iv", async () => {
    const many = { default: { id: "default" } };
    for (let i = 0; i < 500; i += 1) many[`a${i}`] = { id: `a${i}` };
    setConfig(baseConfig({ agents: many }));
    const mark = stub.calls.length;
    const logMark = logs.length;
    await main.retain("smoke");
    let state;
    try { state = JSON.parse(readText(STATE_FILE) ?? "{}"); } catch { state = {}; }
    check("P7iv", "over 500 configured agents: no retain is sent", retainsSince(mark).length === 0, `${retainsSince(mark).length} sent, of ${retainsSince(mark)[0]?.body.ids.length ?? 0} ids`);
    check("P7iv", "the state file records overLimit (501) and the gateway logs it", state.overLimit === 501 && logs.slice(logMark).some((line) => line.includes("more than 500")), JSON.stringify({ overLimit: state.overLimit, logs: logs.slice(logMark) }));
    const agents = checkOf(await doctor(), "sandbox.agents");
    check("P7iv", "the doctor warns: more than 500", agents?.severity === "warn" && agents.title.includes("more than 500"), JSON.stringify(agents));
    setConfig(baseConfig());
    const mark2 = stub.calls.length;
    await main.retain("smoke");
    let after;
    try { after = JSON.parse(readText(STATE_FILE) ?? "{}"); } catch { after = {}; }
    check("P7iv", "control: back under 500, a retain is sent and overLimit is gone", retainsSince(mark2).length === 1 && after.overLimit === undefined, JSON.stringify(after.overLimit));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // SW: a hand edit on the host removes helper from the config file; nothing goes through the gateway, so no
  // afterConfigWrite runs. Only the sweep at start (start() runs it, then the retain; the 2-minute timer does the same)
  // removes helper's token, credential and egress entry: the retain at start alone would leave them.
  await section("SW", async () => {
    setConfig(baseConfig());
    writeLists(LISTS());
    if (!secretOf(TOKENS, CA_HELPER) || !secretOf(CREDENTIALS, CA_HELPER)) await main.ensure(CA_HELPER).catch(() => undefined);
    const had = filesOf([CA_HELPER])[0];
    const hadEntry = Object.hasOwn(readLists().agents, CA_HELPER);
    setConfig(baseConfig({ agents: { default: { id: "default" } } }));
    const fresh = use(makeClient());
    const mark = stub.calls.length;
    fresh.start();
    const gone = () => !existsSync(join(TOKENS, CA_HELPER)) && !existsSync(join(CREDENTIALS, CA_HELPER)) && !Object.hasOwn(readLists().agents, CA_HELPER);
    const swept = await waitFor(() => gone() && retainsSince(mark).length > 0, 10_000);
    fresh.stop();
    main = fresh;
    check("SW", "a client's start sweeps an agent removed from the config by hand: its token, credential and egress entry are gone", Boolean(had[1] && had[2]) && hadEntry && swept && gone(), JSON.stringify({ had: [Boolean(had[1]), Boolean(had[2]), hadEntry], token: existsSync(join(TOKENS, CA_HELPER)), credential: existsSync(join(CREDENTIALS, CA_HELPER)), entry: Object.hasOwn(readLists().agents, CA_HELPER) }));
    check("SW", "and its retain at start keeps only the agents the file still names", same(retainsSince(mark)[0]?.body.ids, [CA_DEFAULT]), JSON.stringify(retainsSince(mark)[0]?.body));
    // SW, the periodic tick (2 minutes in the gateway; 300 ms here): a hand edit made after start is swept on a later
    // tick, with no start and no afterConfigWrite. Without the sweep on the tick, helper's files would stay.
    setConfig(baseConfig());
    writeLists(LISTS());
    await main.ensure(CA_HELPER).catch(() => undefined);
    const tickMark = stub.calls.length;
    const ticking = use(makeClient({}, { retainEveryMs: 300 }));
    ticking.start();
    await waitFor(() => retainsSince(tickMark).length > 0, 10_000);
    const keptAfterStart = Boolean(secretOf(TOKENS, CA_HELPER)) && Boolean(secretOf(CREDENTIALS, CA_HELPER)) && Object.hasOwn(readLists().agents, CA_HELPER);
    setConfig(baseConfig({ agents: { default: { id: "default" } } }));
    const tickSwept = await waitFor(gone, 10_000);
    ticking.stop();
    main = ticking;
    check("SW", "the periodic sweep removes an agent taken out of the config by hand after start (its token, credential and egress entry)", keptAfterStart && tickSwept, JSON.stringify({ keptAfterStart, token: existsSync(join(TOKENS, CA_HELPER)), entry: Object.hasOwn(readLists().agents, CA_HELPER) }));
    // SW, the lock: a sweep asked for while a config write holds the admin lock reads the config after that write.
    // Here the write (inside the lock) adds helper back and writes its token and credential; a sweep that read the
    // config before waiting for the lock would delete them once the lock is released.
    setConfig(baseConfig({ agents: { default: { id: "default" } } }));
    writeLists(LISTS());
    let queuedSweep;
    await withAdminWriteLock(async () => {
      queuedSweep = main.sweep();
      setConfig(baseConfig());
      mkdirSync(TOKENS, { recursive: true, mode: 0o700 });
      mkdirSync(CREDENTIALS, { recursive: true, mode: 0o700 });
      writeFileSync(join(TOKENS, CA_HELPER), `${"t".repeat(43)}\n`, { mode: 0o600 });
      writeFileSync(join(CREDENTIALS, CA_HELPER), `${"c".repeat(43)}\n`, { mode: 0o600 });
    });
    const sweptQueued = await queuedSweep;
    check("SW", "a sweep asked for while a config write holds the lock reads the config after that write: the agent it adds keeps its files", !sweptQueued.includes(CA_HELPER) && existsSync(join(TOKENS, CA_HELPER)) && existsSync(join(CREDENTIALS, CA_HELPER)) && Object.hasOwn(readLists().agents, CA_HELPER), JSON.stringify({ sweptQueued, token: existsSync(join(TOKENS, CA_HELPER)), entry: Object.hasOwn(readLists().agents, CA_HELPER) }));
    // P7ii, the alias (as ruled on plan v2.2 2.22 point 7(ii)): an agent that becomes the default agent's alias is still in
    // the config, so the sweep keeps its token, credential and egress approvals; its sandbox goes, since the retain no
    // longer lists it (the manager removes it); setting the alias back finds them all. A sweep of alias ids deletes them.
    const CA_MAIN = gw.configuredAgentSandboxId("main");
    const withMain = () => baseConfig({ agents: { ...TWO_AGENTS(), main: { id: "main" } } });
    setConfig(withMain());
    writeLists({ ...LISTS(), agents: { ...LISTS().agents, [CA_MAIN]: ["main.example.org"] } });
    await main.ensure(CA_MAIN).catch(() => undefined);
    const mainFiles = () => Boolean(secretOf(TOKENS, CA_MAIN)) && Boolean(secretOf(CREDENTIALS, CA_MAIN)) && Object.hasOwn(readLists().agents, CA_MAIN);
    const hadMain = mainFiles();
    setConfig({ ...withMain(), routing: { defaultAgentId: "main" } });
    const aliasMark = stub.calls.length;
    const sweptAlias = await main.sweep();
    await main.retain("smoke");
    const aliasRetain = retainsSince(aliasMark)[0];
    const keptWhileAlias = mainFiles();
    setConfig(withMain());
    await main.sweep();
    check("P7ii", "an agent that becomes the default agent's alias keeps its token, credential and egress approvals, its sandbox goes, and setting the alias back finds them", hadMain && !sweptAlias.includes(CA_MAIN) && keptWhileAlias && Boolean(aliasRetain) && !aliasRetain.body.ids.includes(CA_MAIN) && (aliasRetain.answer?.[1]?.removed ?? []).includes(CA_MAIN) && mainFiles(), JSON.stringify({ hadMain, sweptAlias, keptWhileAlias, ids: aliasRetain?.body.ids, removed: aliasRetain?.answer?.[1]?.removed, after: mainFiles() }));
    setConfig(baseConfig());
    writeLists(LISTS());
    setConfig(baseConfig());
    writeLists(LISTS());
  });

  // ---------------------------------------------------------------------------------------------------------------
  // CL5 (in process): the Agents page's DELETE through handleAdminAgentsWrite with the gateway's own lock binding, and
  // the hook index.ts gives it. Only the route awaiting sandboxAfterRemoval has these done before it answers.
  await section("CL5", async () => {
    setConfig(baseConfig());
    writeLists(LISTS());
    await main.ensure(CA_HELPER).catch(() => undefined);
    const listing = { providers: [], models: [] };
    const context = { config, configError: false, configPath: CONFIG_PATH, paths: core.runtimePathsFromEnv() };
    const views = await buildAgentViews(context, { modelListing: async () => listing, running: () => false });
    const etag = views.views.find((view) => view.id === "helper")?.etag;
    const mark = stub.calls.length;
    const res = {};
    const deps = adminAgentsWriteDepsWithLock({
      sendJson: (r, status, body) => {
        r.status = status;
        r.body = body;
        r.seen = { token: existsSync(join(TOKENS, CA_HELPER)), credential: existsSync(join(CREDENTIALS, CA_HELPER)), entry: Object.hasOwn(readLists().agents, CA_HELPER), retains: retainsSince(mark).map((c) => c.body.ids) };
      },
      modelListing: async () => listing,
      running: () => false,
      configUnreadableText: "the config can't be read",
      readBody: async (req) => req.body,
      readConfig: () => { const loaded = core.loadMindStoneConfig(CONFIG_PATH); return loaded.config ? { config: loaded.config } : { error: String(loaded.error ?? "missing") }; },
      writeConfig: (next) => writeFileSync(CONFIG_PATH, `${JSON.stringify(next, null, 2)}\n`),
      advancedSettings: () => true,
      audit: () => {},
      personaProblem: () => () => undefined,
      formationMarkerPath: (id) => join(WORK, `formation-${id}.json`),
      // index.ts's own hook (adminAgentsWriteDeps): the client's afterConfigWrite under the lock the route holds.
      sandboxAfterRemoval: async () => { await main.afterConfigWrite({ locked: true }); },
    });
    await handleAdminAgentsWrite({ method: "DELETE", headers: { "if-match": etag ?? "" } }, res, new URL("http://gateway/admin/agents/helper"), context, deps);
    check("CL5", "DELETE /admin/agents/helper (in process) answers 200", res.status === 200, JSON.stringify(res.body));
    check("CL5", "DELETE /admin/agents/helper: the sweep and a retain without helper's id ran before the route answered", Boolean(res.seen) && !res.seen.token && !res.seen.credential && !res.seen.entry && res.seen.retains.some((ids) => !ids.includes(CA_HELPER) && ids.includes(CA_DEFAULT)), JSON.stringify(res.seen));
    config = core.loadMindStoneConfig(CONFIG_PATH).config ?? config;
    setConfig(baseConfig());
    writeLists(LISTS());
  });

  // ---------------------------------------------------------------------------------------------------------------
  // GW8 (R29): only the client's project agent (both variables) gives default project:true; every other turn, and every
  // turn without MINDSTONE_PROJECT_AGENT, gets none. MINDSTONE_PROJECT_DIR is also in this process's environment, so a
  // gateway that took the shared sandbox's project would show it here.
  let projectClient;
  await section("GW8", async () => {
    process.env.MINDSTONE_PROJECT_DIR = PROJECT_DIR;
    projectClient = use(makeClient({ MINDSTONE_PROJECT_DIR: PROJECT_DIR, MINDSTONE_PROJECT_AGENT: "default" }));
    const mark = stub.calls.length;
    const D = turn("default", "agent:default:project", { label: "gw8-d" });
    const H = turn("helper", "agent:helper:project", { label: "gw8-h" });
    check("GW8", "default's tool options carry project (it is the project agent)", D.sandbox?.project === true, JSON.stringify(D.sandbox?.project));
    check("GW8", "default's tools work in /workspace/project", Boolean(D.tools.bash) && D.tools.bash.description.includes(`Working folder: ${gw.SANDBOX_PROJECT_ROOT}.`), D.tools.bash?.description);
    // The exec server here has no project mounted: it answers ENOPROJECT, as a sandbox without the mount does.
    await run(D.tools.bash, { command: "pwd" });
    const dEnsure = ensuresSince(mark, CA_DEFAULT)[0];
    check("GW8", "default's ensure sends project:true and the project agent's 64 MB workspace", dEnsure?.body.project === true && same(dEnsure.body.limits, { ...LIMITS, workspaceMb: 64 }), JSON.stringify(dEnsure?.body && { project: dEnsure.body.project, limits: dEnsure.body.limits }));
    check("GW8", "default's command was sent to /workspace/project", execCalls.some((call) => call.label === "gw8-d" && call.path === "/v1/exec" && call.body?.cwd === gw.SANDBOX_PROJECT_ROOT), JSON.stringify(execCalls.filter((c) => c.label === "gw8-d").map((c) => c.body)));
    check("GW8", "helper's turn has no project", Boolean(H.sandbox) && H.sandbox.project === undefined && Boolean(H.tools.bash) && !H.tools.bash.description.includes(gw.SANDBOX_PROJECT_ROOT), JSON.stringify(H.sandbox?.project));
    const rh = await run(H.tools.bash, { command: "echo in-its-folder; pwd" });
    const hEnsure = ensuresSince(mark, CA_HELPER)[0];
    check("GW8", "helper's ensure sends project:false with the host's workspace", hEnsure?.body.project === false && same(hEnsure.body.limits, LIMITS), JSON.stringify(hEnsure?.body && { project: hEnsure.body.project, limits: hEnsure.body.limits }));
    const folder = gw.sandboxWorkdirForSession("agent:helper:project");
    const hExec = stub.execFor(CA_HELPER);
    check("GW8", "helper's command runs in its conversation folder and succeeds", rh.ok && rh.text.endsWith("[exit 0]") && Boolean(hExec) && rh.text.includes(join(realpathSync(hExec.workspace), posix.basename(folder))) && execCalls.some((call) => call.label === "gw8-h" && call.path === "/v1/exec" && call.body?.cwd === folder), rh.text);
    D.end();
    H.end();
    await settle();

    const loose = use(makeClient({ MINDSTONE_PROJECT_DIR: PROJECT_DIR }));
    const mark2 = stub.calls.length;
    const D2 = turn("default", "agent:default:loose", { label: "gw8-d2" });
    const H2 = turn("helper", "agent:helper:loose", { label: "gw8-h2" });
    await run(D2.tools.bash, { command: "true" });
    await run(H2.tools.bash, { command: "true" });
    const sent = ensuresSince(mark2);
    check("GW8", "with MINDSTONE_PROJECT_DIR and no MINDSTONE_PROJECT_AGENT, every turn sends project:false and has no project", sent.length === 2 && sent.every((c) => c.body.project === false) && D2.sandbox?.project === undefined && H2.sandbox?.project === undefined && loose.projectIdFor(config) === undefined, JSON.stringify({ sent: sent.map((c) => [c.id, c.body.project]), d: D2.sandbox?.project, h: H2.sandbox?.project }));
    D2.end();
    H2.end();
    await settle();
    delete process.env.MINDSTONE_PROJECT_DIR;
    use(main);
  });

  // ---------------------------------------------------------------------------------------------------------------
  // ID: which configured agent a turn's sandbox is for, through installSandboxManagerClient and piSessionRunnerOptions.
  await section("ID", async () => {
    const CA_MAIN = contractSandboxId("main");
    try {
      // routing.defaultAgentId names default's alias: a connector turn runs as "main", a Console turn as "default". Only
      // sandboxAgentName makes both one sandbox; agents.main is configured, so without it "main" gets its own (CA_MAIN).
      setConfig({ ...baseConfig({ agents: { default: { id: "default" }, main: { id: "main" }, helper: { id: "helper" } } }), routing: { defaultAgentId: "main" } });
      use(makeClient({ MINDSTONE_PROJECT_DIR: PROJECT_DIR, MINDSTONE_PROJECT_AGENT: "main" }));
      const mark = stub.calls.length;
      const M = turn("main", "agent:main:alias", { label: "id-main" });
      const D = turn("default", "agent:default:alias", { label: "id-default" });
      // Neither turn is the project turn (A1, below), so each command runs in its conversation folder and succeeds.
      const rm = await run(M.tools.bash, { command: "true" });
      const rd = await run(D.tools.bash, { command: "true" });
      const ids = ensuresSince(mark).map((c) => c.id);
      check("ID", "with routing.defaultAgentId main, a turn whose store agentId is main uses default's sandbox (the same as a default turn)", Boolean(M.tools.bash && D.tools.bash) && ids.length === 2 && ids.every((id) => id === CA_DEFAULT), JSON.stringify({ ids, main: CA_MAIN, error: String(M.error ?? D.error ?? "") }));
      // A1 (plan v2.2 2.24): MINDSTONE_PROJECT_AGENT=main, which is now the default agent's alias. The guard and the
      // manager approved the name the installer wrote (main), and the gateway names the alias's sandbox default, so no
      // sandbox it asks for may have the folder: no turn is sent with project true (fail closed), and the default agent's
      // tools still work, in its own sandbox with no project mount. The installer's --project-agent keeps the alias as
      // default; doctor's DR3 says to re-run it.
      const sent = ensuresSince(mark);
      const idExecs = execCalls.filter((call) => (call.label === "id-main" || call.label === "id-default") && call.path === "/v1/exec");
      check("ID", "with MINDSTONE_PROJECT_AGENT=main (the default agent's alias) and a project folder, no turn is sent with project:true, and the default agent's tools still work without the folder",
        M.sandbox?.project === undefined && D.sandbox?.project === undefined && sent.length === 2 && sent.every((c) => c.body.project === false && c.answer?.[0] === 200)
          && rm.ok && rm.text.endsWith("[exit 0]") && rd.ok && rd.text.endsWith("[exit 0]")
          && ["id-main", "id-default"].every((label) => idExecs.some((call) => call.label === label)) && idExecs.every((call) => call.body?.cwd !== gw.SANDBOX_PROJECT_ROOT && !String(call.body?.cwd ?? "").startsWith(`${gw.SANDBOX_PROJECT_ROOT}/`)),
        JSON.stringify({ project: [M.sandbox?.project, D.sandbox?.project], sent: sent.map((c) => [c.id, c.body.project, c.answer?.[0]]), runs: [rm.text, rd.text], cwd: idExecs.map((call) => call.body?.cwd) }));
      const alias = checkOf(await doctor({ MINDSTONE_PROJECT_DIR: PROJECT_DIR, MINDSTONE_PROJECT_AGENT: "main" }), "sandbox.project");
      check("ID", "with MINDSTONE_PROJECT_AGENT=main (the default agent's alias), doctor's sandbox.project warns to re-run the installer with --project-agent default",
        alias?.severity === "warn" && alias.title === "The project agent is now the default agent's alias: re-run the installer with --project-agent default", JSON.stringify(alias));
      M.end();
      D.end();
      await settle();

      // An id that isn't a configured agent: no sandbox tools at all (sandbox mode takes the built-ins), never the
      // shared sandbox. Only the per-agent condition keeps the shared sandbox's options off it.
      const S = turn("stranger", "agent:stranger:main", { label: "id-stranger" });
      check("ID", "a turn for an id that isn't a configured agent gets no sandbox tools (no sandbox, no built-ins), never the shared sandbox", S.error === undefined && Boolean(S.options) && S.options.sandbox === undefined && Array.isArray(S.options.builtinTools) && S.options.builtinTools.length === 0, JSON.stringify({ url: S.options?.sandbox?.url, builtins: S.options?.builtinTools, error: String(S.error ?? "") }));

      // A User store: its id is also listed in the config here (a config.agents key starting ua- keeps working while
      // User agents are off), so only the store's kind decides. The control is the same id on the default store.
      setConfig({ ...config, agents: { ...config.agents, "ua-smoke1": { id: "ua-smoke1" } } });
      const userPaths = { ...core.tryPathsForAgent("default", { config }).paths, agentId: "ua-smoke1", store: "user", agentRoot: join(DATA, "agents", "ua-smoke1") };
      const U = turn("ua-smoke1", "agent:ua-smoke1:main", { label: "id-user", paths: userPaths });
      const C = turn("ua-smoke1", "agent:ua-smoke1:main", { label: "id-user-control", paths: { ...userPaths, store: "default" } });
      check("ID", "a turn on a User store (paths.store user) gets no per-agent sandbox, even for an id the config lists", U.error === undefined && Boolean(U.options) && U.options.sandbox === undefined && C.options?.sandbox !== undefined, JSON.stringify({ user: U.options?.sandbox?.url ?? null, control: Boolean(C.options?.sandbox), error: String(U.error ?? "") }));
      U.end();
      C.end();
    } finally {
      setConfig(baseConfig());
      use(main);
      await settle();
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // DR3: the doctor starts no sandbox unless asked. Only the `live` option (the CLI's --sandbox-live) sends an ensure,
  // and only while shell tools are In the sandbox.
  await section("DR3", async () => {
    setConfig(baseConfig());
    await main.ensure(CA_DEFAULT).catch(() => undefined);
    const projectEnv = { MINDSTONE_PROJECT_DIR: PROJECT_DIR, MINDSTONE_PROJECT_AGENT: "default" };
    const mark = stub.calls.length;
    const quiet = checkOf(await doctor(projectEnv), "sandbox.project");
    check("DR3", "by default the doctor sends no ensure (the stub records none)", ensuresSince(mark).length === 0, `${ensuresSince(mark).length} ensures`);
    check("DR3", "by default sandbox.project reports the project agent's last ensure from the state file", quiet?.severity === "info" && quiet.title.startsWith("default's sandbox last started fine, at "), JSON.stringify(quiet));
    const mark2 = stub.calls.length;
    const live = checkOf(await doctor(projectEnv, { live: { ensure: (id) => projectClient.ensure(id) } }), "sandbox.project");
    check("DR3", "with live the doctor sends one ensure, for the project agent", ensuresSince(mark2).length === 1 && ensuresSince(mark2, CA_DEFAULT).length === 1 && Boolean(live) && live.title.includes("live"), JSON.stringify({ ensures: ensuresSince(mark2).map((c) => c.id), live }));
    const unnamed = checkOf(await doctor({ MINDSTONE_PROJECT_DIR: PROJECT_DIR }), "sandbox.project");
    check("DR3", "a project folder with no MINDSTONE_PROJECT_AGENT warns", unnamed?.severity === "warn" && unnamed.title.includes("no agent is named for it"), JSON.stringify(unnamed));
    const unknown = checkOf(await doctor({ MINDSTONE_PROJECT_DIR: PROJECT_DIR, MINDSTONE_PROJECT_AGENT: "nobody" }), "sandbox.project");
    check("DR3", "a project agent that isn't configured warns", unknown?.severity === "warn" && unknown.title.includes("isn't a configured agent"), JSON.stringify(unknown));

    // Live, with shell tools Off: only the check on sandbox.enabled keeps doctor from starting a sandbox the gateway's
    // retains (ids []) would not keep.
    setConfig(baseConfig({ sandbox: { enabled: false } }));
    const offMark = stub.calls.length;
    const off = checkOf(await doctor(projectEnv, { live: { ensure: (id) => projectClient.ensure(id) } }), "sandbox.project");
    setConfig(baseConfig());
    check("DR3", "with live and shell tools Off (sandbox.enabled false) the doctor sends no ensure and says so", ensuresSince(offMark).length === 0 && Boolean(off) && off.title.startsWith("Shell tools aren't In the sandbox"), JSON.stringify({ ensures: ensuresSince(offMark).length, off }));

    // The pin (in process): doctor's client as the CLI builds it (initialGeneration 0, writeState false) starts the
    // project agent's sandbox; then the gateway's client (main, from the clock) retains without it (shell tools Off).
    // The stub's retain keeps a sandbox whose creating ensure carried a generation at or above the retain's, as
    // manager.mjs does (the manager's 3-minute ensure mark is not modelled: see the stub). So only generation 0 gets it
    // removed; the control, a doctor's client started from the clock, shows the stub's rule keeps it.
    const doctorClient = (initialGeneration) => gw.createSandboxManagerClient({
      manager: { url: stub.url, tokenFile: managerTokenFile },
      runtimeDir: RUNTIME,
      loadConfig,
      egressLists: { read: () => core.readSandboxEgress(DATA), write: () => { throw new Error("doctor never writes the egress lists"); }, lock: (fn) => fn() },
      env: { ...HOST_ENV, ...projectEnv },
      fetchImpl: fetch,
      urlFor: (id, address) => stub.urlFor(id, address),
      writeState: false,
      ...(initialGeneration === undefined ? {} : { initialGeneration }),
      log: (line) => logs.push(line),
    });
    const pinned = async (client) => {
      await stub.drop(CA_DEFAULT);
      setConfig(baseConfig());
      const m = stub.calls.length;
      await client.ensure(CA_DEFAULT).catch(() => undefined);
      const sent = ensuresSince(m, CA_DEFAULT)[0];
      setConfig(baseConfig({ sandbox: { enabled: false } }));
      const r = stub.calls.length;
      await main.retain("smoke");
      setConfig(baseConfig());
      const answer = retainsSince(r).at(-1)?.answer;
      return { generation: sent?.body.generation, started: sent?.answer?.[1]?.started, retain: answer?.[0], removed: answer?.[1]?.removed ?? [] };
    };
    const zero = await pinned(doctorClient(0));
    check("DR3", "a sandbox doctor's client (initialGeneration 0, as the CLI builds it) started is removed by a gateway retain that doesn't keep it (the generation rule; the manager's 3-minute ensure mark isn't modeled by the stub)", zero.generation === 0 && zero.started === true && zero.retain === 200 && zero.removed.includes(CA_DEFAULT), JSON.stringify(zero));
    const clock = await pinned(doctorClient(undefined));
    check("DR3", "control: started by a doctor's client whose generation comes from the clock, the stub's stale-generation rule keeps it", clock.started === true && clock.generation > 0 && clock.retain === 200 && !clock.removed.includes(CA_DEFAULT), JSON.stringify(clock));
    await stub.drop(CA_DEFAULT);

    // The CLI: `mindstone doctor` builds its live client only with --sandbox-live. Each run is a child the smoke awaits
    // (never a synchronous one): the stub runs in this process and must answer the CLI's probe and ensure meanwhile.
    if (existsSync("/.dockerenv")) {
      skip("DR3-cli", "mindstone doctor without and with --sandbox-live, its pin, and --sandbox-live with shell tools Off", "this host is a container: the CLI's stack fetch refuses a loopback manager there, so no leg could tell them apart");
    } else {
      const cli = (args) => runChild("bash", ["-c", 'source scripts/env.sh; exec node packages/mindstone-cli/dist/index.js doctor "$@"', "bash", ...args], {
        timeoutMs: 180_000,
        env: childEnv({ MINDSTONE_AGENT_RUNTIME_DIR: RUNTIME, ...HOST_ENV, ...projectEnv, MINDSTONE_SANDBOX_MANAGER_URL: stub.url, MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile }),
      });
      const tail = (result) => `${(result.stdout ?? "").slice(-600)} ${(result.stderr ?? "").slice(-300)}`;
      // The CLI reads this config file: shell tools In the sandbox, so --sandbox-live asks.
      setConfig(baseConfig());
      const m1 = stub.calls.length;
      const plain = await cli([]);
      check("DR3", "mindstone doctor without --sandbox-live sends no ensure (and reports the per-agent checks)", /sandbox\.manager: /.test(plain.stdout ?? "") && /sandbox\.project: /.test(plain.stdout ?? "") && ensuresSince(m1).length === 0, `${ensuresSince(m1).length} ensures; ${tail(plain)}`);
      // Dropped first, so the CLI's ensure creates the sandbox and the pin below reads the generation it carried.
      await stub.drop(CA_DEFAULT);
      const m2 = stub.calls.length;
      const liveRun = await cli(["--sandbox-live"]);
      const cliEnsure = ensuresSince(m2, CA_DEFAULT)[0];
      check("DR3", "mindstone doctor --sandbox-live sends one ensure, for the project agent", ensuresSince(m2).length === 1 && cliEnsure?.body.project === true, `${ensuresSince(m2).length} ensures; ${tail(liveRun)}`);
      // The pin through the CLI: only the CLI's initialGeneration 0 gets its sandbox removed by the gateway's retain.
      setConfig(baseConfig({ sandbox: { enabled: false } }));
      const r = stub.calls.length;
      await main.retain("smoke");
      setConfig(baseConfig());
      const pinAnswer = retainsSince(r).at(-1)?.answer;
      check("DR3", "a sandbox mindstone doctor --sandbox-live started is removed by a gateway retain that doesn't keep it (the generation rule; the manager's 3-minute ensure mark isn't modeled by the stub)", cliEnsure?.body.generation === 0 && cliEnsure.answer?.[1]?.started === true && pinAnswer?.[0] === 200 && (pinAnswer[1].removed ?? []).includes(CA_DEFAULT), JSON.stringify({ generation: cliEnsure?.body.generation, started: cliEnsure?.answer?.[1]?.started, retain: pinAnswer }));
      setConfig(baseConfig({ sandbox: { enabled: false } }));
      const m3 = stub.calls.length;
      const offRun = await cli(["--sandbox-live"]);
      setConfig(baseConfig());
      check("DR3", "mindstone doctor --sandbox-live with shell tools Off sends no ensure, and says shell tools aren't In the sandbox", ensuresSince(m3).length === 0 && (offRun.stdout ?? "").includes("Shell tools aren't In the sandbox"), `${ensuresSince(m3).length} ensures; ${tail(offRun)}`);
    }
  });

  // ---------------------------------------------------------------------------------------------------------------
  // DR2: only the state file's last ensure (engine_unsupported) fails sandbox.agents; a later good ensure clears it.
  await section("DR2", async () => {
    stub.knobs.unsupported = true;
    const auditMark = audits.length;
    const error = await main.ensure(CA_HELPER).then(() => undefined, (caught) => caught);
    stub.knobs.unsupported = false;
    let state;
    try { state = JSON.parse(readText(STATE_FILE) ?? "{}"); } catch { state = {}; }
    check("DR2", "the client records the refusal in the state file", Boolean(error) && state.lastEnsure?.[CA_HELPER]?.outcome === "engine_unsupported", JSON.stringify(state.lastEnsure?.[CA_HELPER]));
    check("AU", "an ensure refused engine_unsupported is audited sandbox_refused with its code", audits.slice(auditMark).some((e) => e.action === "sandbox_refused" && e.id === CA_HELPER && e.code === "engine_unsupported"), JSON.stringify(audits.slice(auditMark)));
    const agents = checkOf(await doctor(), "sandbox.agents");
    check("DR2", "an ensure refused engine_unsupported fails sandbox.agents", agents?.severity === "fail" && agents.title === "The engine guard says this engine can't run agents' sandboxes", JSON.stringify(agents));
    await main.ensure(CA_HELPER).catch(() => undefined);
    const cleared = checkOf(await doctor(), "sandbox.agents");
    check("DR2", "control: after a good ensure sandbox.agents no longer fails", cleared?.severity === "info", JSON.stringify(cleared));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // DR1: the manager checks the token before the body, so only 400 means reachable with the token.
  await section("DR1", async () => {
    drLines[0] = stub.lines.length;
    const right = checkOf(await doctor(), "sandbox.manager");
    const wrong = checkOf(await doctor({ MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: wrongTokenFile }), "sandbox.manager");
    const none = checkOf(await doctor({ MINDSTONE_SANDBOX_MANAGER_URL: `http://127.0.0.1:${P.nothing}` }), "sandbox.manager");
    drLines[1] = stub.lines.length;
    const outcomes = stub.lines.slice(drLines[0], drLines[1]).map((line) => line.outcome);
    check("DR1", "the right token with an empty body: the manager answers 400 and sandbox.manager passes", right?.severity === "pass" && outcomes[0] === "invalid_request", JSON.stringify({ right, outcomes }));
    check("DR1", "a wrong token (401) fails sandbox.manager", wrong?.severity === "fail" && wrong.title.includes("refuses the gateway's token") && outcomes[1] === "unauthorized", JSON.stringify({ wrong, outcomes }));
    check("DR1", "nothing listening fails sandbox.manager", none?.severity === "fail" && none.title.includes("can't be reached"), JSON.stringify(none));
    // The manager's address is set but its token file can't be read: per-agent mode is installed and broken, never
    // "not installed" (the gateway closes its port on the address alone). Only the address check in the doctor says so.
    const unreadable = await doctor({ MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: join(WORK, "no-such-token") });
    const unreadableManager = checkOf(unreadable, "sandbox.manager");
    check("DR1", "the manager's address with a token file that can't be read: installed, sandbox.manager fails, and gateway.inbound is checked", unreadable.installed === true && unreadableManager?.severity === "fail" && unreadableManager.title.includes("token can't be used") && Boolean(checkOf(unreadable, "gateway.inbound")), JSON.stringify(unreadable));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // EG (doctor): the egress proxy's file must be version 2 in per-agent mode; only the version read from it decides.
  await section("EG-doctor", async () => {
    const v2 = join(WORK, "egress-allow-v2.json");
    const v1 = join(WORK, "egress-allow-v1.json");
    writeFileSync(v2, `${JSON.stringify({ version: 2, allow: ["pypi.org"], agents: [] })}\n`);
    writeFileSync(v1, `${JSON.stringify({ version: 1, allow: ["pypi.org"] })}\n`);
    const two = checkOf(await doctor({ MINDSTONE_EGRESS_ALLOW_FILE: v2 }), "sandbox.egress");
    const one = checkOf(await doctor({ MINDSTONE_EGRESS_ALLOW_FILE: v1 }), "sandbox.egress");
    check("EG", "doctor's sandbox.egress passes with MINDSTONE_EGRESS_ALLOW_FILE at a version 2 file", two?.severity === "pass", JSON.stringify(two));
    check("EG", "doctor's sandbox.egress fails with MINDSTONE_EGRESS_ALLOW_FILE at a version 1 file", one?.severity === "fail" && one.title.includes("version 2"), JSON.stringify(one));
    // The manager's network map (S5a mounts it read-only in the gateway): present and readable passes with its count;
    // missing, or not a JSON object, fails. Without the check, a stack whose manager never wrote it looks healthy.
    const mapFile = join(WORK, "networks.json");
    const mapCheck = async (env) => ((await doctor(env))?.checks ?? []).find((c) => c.id === "sandbox.egress" && c.title.includes("network map"));
    writeFileSync(mapFile, `${JSON.stringify({ "10.210.0.3": CA_DEFAULT, "10.210.1.3": CA_HELPER })}\n`);
    const present = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: mapFile });
    rmSync(mapFile, { force: true });
    const missing = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: mapFile });
    writeFileSync(mapFile, "[1,2]\n");
    const notObject = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: mapFile });
    rmSync(mapFile, { force: true });
    check("EG", "doctor's sandbox.egress passes with the manager's network map present, and fails when it is missing or isn't a map", present?.severity === "pass" && present.title.includes("2 sandbox networks") && missing?.severity === "fail" && notObject?.severity === "fail", JSON.stringify({ present, missing, notObject }));

    // S2-3: the manager writes the map and doctor reads it in the gateway's process, so the read follows no link, never
    // blocks, and takes only a regular file of at most 1 MiB. Each row below has the same good map reachable beside it
    // (a control that passes), so only the rule named fails it.
    const GOOD = `${JSON.stringify({ "10.210.0.3": CA_DEFAULT, "10.210.1.3": CA_HELPER })}\n`;
    writeFileSync(mapFile, GOOD);
    const control = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: mapFile });

    // A FIFO with no writer: opened without O_NONBLOCK, the open blocks this whole process (doctor's read is synchronous),
    // so no timer here could fire. A worker thread is the watchdog: 8 s in, it opens the FIFO for writing without
    // blocking (that succeeds only while a reader waits in open), which lets a blocked open return. A doctor that took
    // the watchdog's 8 s fails the 5 s bound; a non-blocking one returns at once and the worker is stopped before then.
    const fifo = join(WORK, "networks.fifo");
    const made = spawnSync("mkfifo", [fifo]);
    if (made.status !== 0) check("EG", "doctor's sandbox.egress fails on a FIFO at the map path, and returns within 5 seconds", false, `control: mkfifo failed: ${String(made.stderr ?? made.error)}`);
    else {
      const watchdog = new Worker(`
        const { openSync, closeSync, constants } = require("node:fs");
        const { workerData } = require("node:worker_threads");
        setTimeout(() => { try { closeSync(openSync(workerData.fifo, constants.O_WRONLY | constants.O_NONBLOCK)); } catch {} }, 8000);
      `, { eval: true, workerData: { fifo } });
      watchdog.on("error", () => {});
      await new Promise((resolve) => watchdog.once("online", resolve));
      const started = performance.now();
      const onFifo = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: fifo });
      const ms = Math.round(performance.now() - started);
      await watchdog.terminate();
      rmSync(fifo, { force: true });
      check("EG", "doctor's sandbox.egress fails on a FIFO at the map path, and returns within 5 seconds", control?.severity === "pass" && onFifo?.severity === "fail" && ms < 5000, JSON.stringify({ control, onFifo, ms }));
    }

    // A link to the good map: read through the link it would pass (the control reads the same file).
    const link = join(WORK, "networks-link.json");
    symlinkSync(mapFile, link);
    const viaLink = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: link });
    rmSync(link, { force: true });
    check("EG", "doctor's sandbox.egress fails on a symlink to a real map file (the read follows no link)", control?.severity === "pass" && viaLink?.severity === "fail", JSON.stringify({ control, viaLink }));

    // The good map padded with JSON whitespace past 1 MiB: still valid JSON with the same two entries, so only the size
    // refuses it.
    const big = join(WORK, "networks-big.json");
    writeFileSync(big, `${GOOD.trimEnd()}${" ".repeat(1_048_576)}\n`);
    const bigSize = statSync(big).size;
    const overLimit = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: big });
    rmSync(big, { force: true });
    check("EG", "doctor's sandbox.egress fails on a map file over 1 MiB", control?.severity === "pass" && bigSize > 1_048_576 && overLimit?.severity === "fail", JSON.stringify({ control, bigSize, overLimit }));

    // The proxy's rule (sandbox/egress/proxy.mjs): an entry counts only with an IPv4 key and a ua- (1 to 37 characters
    // after the prefix) or ca- (20 hex) value. Two of these seven do; counting every key gives 7.
    writeFileSync(mapFile, `${JSON.stringify({
      "10.210.0.3": CA_DEFAULT,
      "10.210.4.3": "ua-k3x9q2m8p1z7",
      "fd00:10::3": CA_HELPER,
      "sbx-host": CA_HELPER,
      "10.210.5.3": "not-a-sandbox",
      "10.210.6.3": 7,
      "10.210.7.3": `ua-${"a".repeat(38)}`,
    })}\n`);
    const counted = await mapCheck({ MINDSTONE_EGRESS_NETWORK_MAP: mapFile });
    rmSync(mapFile, { force: true });
    check("EG", "doctor counts the network map by the proxy's rule (a non-IPv4 key or a value that isn't a sandbox id isn't counted)", counted?.severity === "pass" && counted.title.includes("(2 sandbox networks)"), JSON.stringify(counted));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // CR: the two secrets, their files, and where they may and may not appear.
  await section("CR", async () => {
    remember();
    for (const id of [CA_DEFAULT, CA_HELPER]) {
      const token = secretOf(TOKENS, id);
      const credential = secretOf(CREDENTIALS, id);
      const name = id === CA_DEFAULT ? "default" : "helper";
      check("CR", `a sandbox's credential and token differ (${name}), each 32 random bytes as base64url`, Boolean(token && credential) && SECRET.test(token) && SECRET.test(credential) && token !== credential, "");
      check("CR", `${name}'s token and credential files are 0600`, modeOf(join(TOKENS, id)) === 0o600 && modeOf(join(CREDENTIALS, id)) === 0o600, `${modeOf(join(TOKENS, id)).toString(8)} ${modeOf(join(CREDENTIALS, id)).toString(8)}`);
    }
    check("CR", "the token and credential folders are 0700", modeOf(TOKENS) === 0o700 && modeOf(CREDENTIALS) === 0o700, `${modeOf(TOKENS).toString(8)} ${modeOf(CREDENTIALS).toString(8)}`);
    check("CR", "the state file is 0600", modeOf(STATE_FILE) === 0o600, modeOf(STATE_FILE).toString(8));
    const secrets = [...seen.tokens, ...seen.credentials];
    const leaked = (textToSearch) => secrets.filter((secret) => textToSearch.includes(secret)).length;
    const clientText = [...logs, JSON.stringify(audits), readText(STATE_FILE) ?? ""].join("\n");
    check("CR", "no token or credential appears in the client's log lines, audit events or state file", seen.tokens.size >= 2 && leaked(clientText) === 0, `${leaked(clientText)} found in ${seen.tokens.size + seen.credentials.size} secrets`);
    let outOfPlace = 0;
    let badHash = 0;
    let badCredential = 0;
    for (const request of stub.requests) {
      const body = request.json;
      if (body && typeof body === "object" && body.action === "ensure") {
        if (![...seen.tokens].some((token) => sha256(token) === body.tokenSha256)) badHash += 1;
        if (!seen.credentials.has(body.egressCredential)) badCredential += 1;
        const { egressCredential: _credential, ...rest } = body;
        outOfPlace += leaked(JSON.stringify(rest));
      } else {
        outOfPlace += leaked(request.raw);
      }
    }
    check("CR", "the manager got each token only as its SHA-256, and each credential only as egressCredential", stub.requests.some((r) => r.json?.action === "ensure") && outOfPlace === 0 && badHash === 0 && badCredential === 0, JSON.stringify({ outOfPlace, badHash, badCredential }));
  });

  // ---------------------------------------------------------------------------------------------------------------
  // RUN: every request the clients sent was one the manager takes. The doctor's probe (an empty body, so no action:
  // the manager logs "?") is the one request refused on purpose, by every doctor run.
  const refusedLines = stub.lines.filter((line) => line.manager !== "?" && !refusedOnPurpose.has(line) && !["ok", "all_busy", "engine_unsupported"].includes(line.outcome));
  check("RUN", "every request the clients sent passed the manager's own checks", refusedLines.length === 0, JSON.stringify(refusedLines.slice(0, 5)));
  check("RUN", "every exec server the stub started came up in per-agent mode", stub.problems.length === 0, stub.problems.join(" | "));

  // ---------------------------------------------------------------------------------------------------------------
  // CL6 and CL5 live: a real gateway (scripts/start-gateway.sh) with the manager's address and token in its environment.
  await section("CL6", liveGateway);
} finally {
  await stub.close().catch(() => undefined);
}

check("RUN", "no promise was rejected with nothing to catch it", unhandled.length === 0, unhandled.join(" | "));
rmSync(WORK, { recursive: true, force: true });
console.log(`${rows} rows, ${failed} failed, ${skipped} legs skipped`);
if (failed > 0) process.exit(1);
console.log(`PASS: the gateway's per-agent sandbox client keeps each configured agent in its own sandbox with its own token, asks the manager only as it should, and never loses the Admin's data (#396, S4)${skipped > 0 ? `; ${skipped} legs were skipped (the SKIP lines above) and this pass doesn't cover them` : ""}`);
process.exit(0);

// -------------------------------------------------------------------------------------------------------------------
function childEnv(extra) {
  const env = {};
  for (const [name, value] of Object.entries(BASE_ENV)) {
    if (/^(MINDSTONE_|PI_CODING_AGENT_)/.test(name) && name !== "MINDSTONE_SMOKE_PORT_BASE") continue;
    env[name] = value;
  }
  return { ...env, ...extra };
}

/**
 * A child process the smoke awaits, with its own time limit: never a synchronous one, which would stop this process's
 * event loop, so the stub manager (in this process) couldn't answer the child and its pooled connections would race
 * the stub's keep-alive timeout afterwards.
 */
function runChild(command, args, { env, timeoutMs, cwd = ROOT }) {
  return new Promise((resolve) => {
    let stdout = "";
    let stderr = "";
    const child = spawn(command, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    child.stdout.setEncoding("utf8").on("data", (chunk) => { stdout += chunk; });
    child.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
    const timer = setTimeout(() => { stderr += `\n(stopped by the smoke after ${timeoutMs} ms)`; child.kill("SIGKILL"); }, timeoutMs);
    child.once("error", (error) => { clearTimeout(timer); resolve({ status: null, stdout, stderr: `${stderr}${error.message}` }); });
    child.once("close", (status) => { clearTimeout(timer); resolve({ status, stdout, stderr }); });
  });
}

async function liveGateway() {
  if (existsSync("/.dockerenv")) {
    skip("CL6-live", "PATCH /admin/config/agents on a real gateway", "this host is a container: the gateway's stack fetch refuses a loopback manager there");
    skip("CL5-live", "DELETE /admin/agents/<id> on a real gateway", "this host is a container");
    skip("CF-live", "a cleanup that fails after PATCH /admin/config/agents and DELETE /admin/agents/<id> on a real gateway", "this host is a container");
    return;
  }
  const GWRT = join(WORK, "gw-runtime");
  const GWDATA = join(GWRT, "mindstone");
  const base = childEnv({ MINDSTONE_AGENT_RUNTIME_DIR: GWRT });
  const init = await runChild("bash", ["./scripts/init-runtime.sh"], { env: base, timeoutMs: 120_000 });
  if (init.status !== 0) { fail("CL6", "the gateway's runtime is made (init-runtime.sh)", `${init.stdout}${init.stderr}`); return; }
  const gwConfigPath = join(GWDATA, "config.json");
  const gwConfig = JSON.parse(readFileSync(gwConfigPath, "utf8"));
  const gatewayToken = `agsbx-gateway-${randomBytes(12).toString("hex")}`;
  const adminToken = `agsbx-admin-${randomBytes(12).toString("hex")}`;
  const adminTokenFile = join(WORK, "gw-admin-token");
  writeFileSync(adminTokenFile, `${adminToken}\n`, { mode: 0o600 });
  mkdirSync(join(GWDATA, "secrets"), { recursive: true, mode: 0o700 });
  writeFileSync(join(GWDATA, "secrets", "gateway-token"), `${gatewayToken}\n`, { mode: 0o600 });
  gwConfig.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
  gwConfig.gateway = { ...(gwConfig.gateway ?? {}), auth: { mode: "token", tokenFile: "secrets/gateway-token" }, admin: { tokenFile: adminTokenFile } };
  gwConfig.sandbox = { enabled: true };
  // Exactly these five agents, so the retains' ids are known.
  gwConfig.agents = { default: { ...(gwConfig.agents?.default ?? {}), id: "default" }, helper: { id: "helper" }, helper2: { id: "helper2" }, helper3: { id: "helper3" }, helper4: { id: "helper4" } };
  writeFileSync(gwConfigPath, `${JSON.stringify(gwConfig, null, 2)}\n`);
  const CA_HELPER2 = contractSandboxId("helper2");
  const CA_HELPER3 = contractSandboxId("helper3");
  const CA_HELPER4 = contractSandboxId("helper4");
  // Their files, as earlier ensures would have left them. CF: helper3's and helper4's token "files" are folders, which
  // the sweep's rmSync (no recursive) can't remove, as root too: their cleanup fails once they are removed.
  for (const dir of ["sandbox-tokens", "sandbox-credentials"]) {
    mkdirSync(join(GWRT, dir), { recursive: true, mode: 0o700 });
    for (const id of [CA_DEFAULT, CA_HELPER, CA_HELPER2, CA_HELPER3, CA_HELPER4]) {
      if (dir === "sandbox-tokens" && (id === CA_HELPER3 || id === CA_HELPER4)) {
        mkdirSync(join(GWRT, dir, id), { mode: 0o700 });
        writeFileSync(join(GWRT, dir, id, "keep"), "a folder where a token file would be\n", { mode: 0o600 });
      } else {
        writeFileSync(join(GWRT, dir, id), `${randomBytes(32).toString("base64url")}\n`, { mode: 0o600 });
      }
    }
  }
  core.writeSandboxEgress(GWDATA, { version: 1, agents: { [CA_HELPER]: ["a.example.org"], [CA_HELPER2]: ["b.example.org"], [CA_HELPER3]: ["e.example.org"], [CA_HELPER4]: ["f.example.org"], "ua-keepme2": ["c.example.org"] }, owners: {} });
  const has = (id) => ({
    token: existsSync(join(GWRT, "sandbox-tokens", id)),
    credential: existsSync(join(GWRT, "sandbox-credentials", id)),
    entry: Object.hasOwn(core.readSandboxEgress(GWDATA).agents, id),
  });

  const liveStub = await startStubManager({ port: P.liveManager, tokenFile: managerTokenFile, workDir: join(WORK, "live-stub"), execPorts: [], managerEnv: MANAGER_ENV });
  const logPath = join(WORK, "gateway.log");
  const out = openSync(logPath, "a");
  const child = spawn("bash", ["./scripts/start-gateway.sh"], {
    cwd: ROOT,
    env: { ...base, MINDSTONE_AGENT_GATEWAY_PORT: String(P.gateway), MINDSTONE_SANDBOX_MANAGER_URL: liveStub.url, MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE: managerTokenFile },
    stdio: ["ignore", out, out],
  });
  closeSync(out);
  const exited = new Promise((resolve) => child.once("exit", () => resolve(true)));
  const GW = `http://127.0.0.1:${P.gateway}`;
  const headers = { authorization: `Bearer ${gatewayToken}`, "x-mindstone-admin-token": adminToken, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
  const call = async (method, path, body, extra = {}) => {
    const response = await fetch(`${GW}${path}`, { method, headers: { ...headers, ...extra }, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(120_000) });
    const textBody = await response.text();
    let json;
    try { json = JSON.parse(textBody); } catch { json = undefined; }
    return { status: response.status, json, text: textBody };
  };
  try {
    const up = await waitFor(async () => (await fetch(`${GW}/health`, { signal: AbortSignal.timeout(1000) }).catch(() => undefined))?.ok === true, 60_000);
    if (!up) { fail("CL6", "the gateway starts with the manager's address and token", (readText(logPath) ?? "").slice(-1200)); return; }
    const startRetain = await waitFor(() => liveStub.calls.some((c) => c.action === "retain"), 15_000);
    check("CL6", "the gateway, started in per-agent mode, sends its retain at start", startRetain && same(liveStub.calls.find((c) => c.action === "retain")?.body.ids, sorted([CA_DEFAULT, CA_HELPER, CA_HELPER2, CA_HELPER3, CA_HELPER4])), JSON.stringify(liveStub.calls.map((c) => c.body)));
    await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });

    const mark = liveStub.calls.length;
    const patched = await call("PATCH", "/admin/config/agents", { helper: null });
    const afterPatch = { helper: has(CA_HELPER), retains: liveStub.calls.slice(mark).filter((c) => c.action === "retain").map((c) => c.body.ids) };
    check("CL6", "PATCH /admin/config/agents removing helper answers 200", patched.status === 200, patched.text.slice(0, 400));
    check("CL6", "PATCH /admin/config/agents removing helper: its token, credential and egress entry are gone before the answer", !afterPatch.helper.token && !afterPatch.helper.credential && !afterPatch.helper.entry, JSON.stringify(afterPatch.helper));
    check("CL6", "PATCH /admin/config/agents removing helper: a retain without its id reached the manager before the answer", afterPatch.retains.some((ids) => same(ids, sorted([CA_DEFAULT, CA_HELPER2, CA_HELPER3, CA_HELPER4]))), JSON.stringify(afterPatch.retains));
    const lists = core.readSandboxEgress(GWDATA);
    check("CL6", "the gateway's sweep left helper2's files and the ua- entry alone", has(CA_HELPER2).token && has(CA_HELPER2).credential && has(CA_HELPER2).entry && same(lists.agents["ua-keepme2"], ["c.example.org"]), JSON.stringify(lists));

    const listed = await call("GET", "/admin/agents");
    const etag = listed.json?.agents?.find((agent) => agent.id === "helper2")?.etag;
    const mark2 = liveStub.calls.length;
    const deleted = await call("DELETE", "/admin/agents/helper2", undefined, { "if-match": etag ?? "" });
    const afterDelete = { helper2: has(CA_HELPER2), retains: liveStub.calls.slice(mark2).filter((c) => c.action === "retain").map((c) => c.body.ids) };
    check("CL5", "DELETE /admin/agents/helper2 on the gateway answers 200", deleted.status === 200, `${listed.status} ${deleted.text.slice(0, 400)}`);
    check("CL5", "DELETE /admin/agents/helper2 on the gateway: its token, credential and egress entry are gone, and a retain without its id was sent, before the answer", !afterDelete.helper2.token && !afterDelete.helper2.credential && !afterDelete.helper2.entry && afterDelete.retains.some((ids) => same(ids, sorted([CA_DEFAULT, CA_HELPER3, CA_HELPER4]))), JSON.stringify(afterDelete));

    // CF: a cleanup that fails after the config is written. Only the catch at each site (index.ts: the config patch, and
    // the Agents page's hook) keeps the write answering as saved; the failure is logged by the gateway (its log file).
    const logAt = () => (readText(logPath) ?? "").length;
    const patchLogFrom = logAt();
    const patched3 = await call("PATCH", "/admin/config/agents", { helper3: null });
    const patchLog = (readText(logPath) ?? "").slice(patchLogFrom);
    check("CF", "PATCH /admin/config/agents removing helper3, whose cleanup fails, still answers 200 and logs the failure", patched3.status === 200 && patchLog.includes("sandbox cleanup after the config write failed"), `${patched3.status} ${patched3.text.slice(0, 300)} | ${patchLog.slice(-600)}`);
    const listed4 = await call("GET", "/admin/agents");
    const etag4 = listed4.json?.agents?.find((agent) => agent.id === "helper4")?.etag;
    const deleteLogFrom = logAt();
    const deleted4 = await call("DELETE", "/admin/agents/helper4", undefined, { "if-match": etag4 ?? "" });
    const deleteLog = (readText(logPath) ?? "").slice(deleteLogFrom);
    const auditEvents = (readText(join(GWDATA, "admin", "audit.jsonl")) ?? "").split("\n").filter(Boolean).map((line) => { try { return JSON.parse(line); } catch { return {}; } });
    check("CF", "DELETE /admin/agents/helper4, whose cleanup fails, still answers 200, audits agent_removed and logs the failure", deleted4.status === 200 && auditEvents.some((event) => event.action === "agent_removed" && event.agentId === "helper4") && deleteLog.includes("sandbox cleanup after removing an agent failed"), `${listed4.status} ${deleted4.status} ${deleted4.text.slice(0, 300)} | ${deleteLog.slice(-600)} | ${JSON.stringify(auditEvents.filter((event) => event.agentId === "helper4"))}`);
    const refused = liveStub.lines.filter((line) => line.outcome !== "ok");
    check("RUN", "every request the live gateway sent passed the manager's own checks", refused.length === 0, JSON.stringify(refused.slice(0, 5)));
  } finally {
    child.kill("SIGTERM");
    if (!(await Promise.race([exited, sleep(8000).then(() => false)]))) { child.kill("SIGKILL"); await exited; }
    await liveStub.close().catch(() => undefined);
  }
}
