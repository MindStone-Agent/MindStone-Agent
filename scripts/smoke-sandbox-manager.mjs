// The sandbox manager (#396): rows MG1 to MG14, and S2a's capacity row (MGC), against a stub engine guard on a Unix
// socket (scripts/stub-sandbox-guard.mjs), which checks every call and answer against the guard's schema. The manager's
// own server takes every request, as the gateway will send it. No Docker, no guard, no network but loopback.
// S2b adds CAP1 to CAP3, CAP6, CAP7, RC1 to RC3, RC5 to RC8 and SW1 (the sweep's timer). CAP4 is S2a's MGC row for the
// host's ceiling; CAP5 and RC4 are in scripts/smoke-sandbox-manager-guard.mjs, against the real guard.
// Run by scripts/smoke-sandbox-manager.sh (npm run smoke:sandbox-manager).
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { configuredAgentSandboxId } from "../sandbox/control/contract.mjs";
import { GuardError, assertSpec, canonicalLimits, loadGuardConfig } from "../sandbox/control/guard.mjs";
import { createManager, loadManagerConfig, memoryRuleProblem, serveManager } from "../sandbox/control/manager.mjs";
import { startStubGuard } from "./stub-sandbox-guard.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-manager-"));
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, detail));
const clone = (v) => structuredClone(v);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const BASE = Number(process.env.MINDSTONE_SMOKE_PORT_BASE || 45800);
const MANAGER_TOKEN = createHash("sha256").update(`manager-${process.pid}-${Date.now()}`).digest("hex");
const TOKEN = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
const TOKEN2 = "2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae";
const CRED = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const UA = "ua-k3x9q2m8p1z7";
const UA2 = "ua-m2n4b6v8c0x1";
const UA3 = "ua-p9o8i7u6y5t4";
const UA4 = "ua-r5e4w3q2a1s0";
const UA5 = "ua-z9x8c7v6b5n4";
const PA = configuredAgentSandboxId("default");
const CA = configuredAgentSandboxId("helper");
const UA_LIMITS = { memoryMb: 2048, cpus: 1, pids: 256, workspaceMb: 1024, commandTimeoutSeconds: 300 };
const PA_LIMITS = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 64, commandTimeoutSeconds: 1800 };
const ensureBody = (id, over = {}) => ({
  action: "ensure", id, limits: clone(UA_LIMITS), tokenSha256: TOKEN, egressCredential: CRED, project: false, maxRunning: 8, generation: 1765800000000001, ...over,
});

const tokenFile = join(WORK, "manager-token");
writeFileSync(tokenFile, `${MANAGER_TOKEN}\n`, { mode: 0o600 });
const env = (name, port, extra = {}) => ({
  MINDSTONE_MANAGER_PORT: String(port),
  MINDSTONE_MANAGER_HOST: "127.0.0.1",
  MINDSTONE_MANAGER_TOKEN_FILE: tokenFile,
  MINDSTONE_GUARD_SOCKET: join(WORK, `${name}.sock`),
  MINDSTONE_EGRESS_NETWORK_MAP: join(WORK, `${name}-networks.json`),
  MINDSTONE_SANDBOX_MEMORY: "2g",
  MINDSTONE_SANDBOX_CPUS: "2",
  MINDSTONE_SANDBOX_PIDS: "512",
  MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g",
  MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g",
  MINDSTONE_SANDBOX_MAX_RUNNING: "16",
  MINDSTONE_PROJECT_AGENT: "default",
  ...extra,
});

const servers = [];
const audit = [];
// The manager's own decisions (evict, idle, retain, image, orphan): one line each, checked for secrets too.
const decisions = [];
async function startManager(name, port, extra, options = {}, prepare = () => {}) {
  const e = env(name, port, extra);
  const { config, problems } = loadManagerConfig(e);
  if (problems.length > 0) throw new Error(`manager config ${name}: ${problems.join(", ")}`);
  const stub = await startStubGuard(e.MINDSTONE_GUARD_SOCKET);
  prepare(stub);
  const manager = createManager({ config, log: (line) => decisions.push(line), ...options });
  await manager.start();
  servers.push(await serveManager(manager, config, { log: (line) => audit.push(line) }));
  const post = async (body, { token = MANAGER_TOKEN, method = "POST", path = "/v1/sandbox", raw } = {}) => {
    const headers = { "content-type": "application/json" };
    if (token !== null) headers.authorization = `Bearer ${token}`;
    const response = await fetch(`http://127.0.0.1:${port}${path}`, { method, headers, ...(method === "GET" ? {} : { body: raw ?? JSON.stringify(body) }) });
    const text = await response.text();
    let json;
    try { json = JSON.parse(text); } catch { json = undefined; }
    return { status: response.status, json };
  };
  return { stub, manager, config, post, map: () => JSON.parse(readFileSync(e.MINDSTONE_EGRESS_NETWORK_MAP, "utf8")) };
}

// A map left from before, naming a sandbox that is gone: the manager's start clears it.
writeFileSync(join(WORK, "main-networks.json"), JSON.stringify({ "10.99.0.2": "ua-gone" }));
const main = await startManager("main", BASE + 91);
const clearedAtStart = readFileSync(join(WORK, "main-networks.json"), "utf8");
const noProject = await startManager("noproject", BASE + 92, { MINDSTONE_PROJECT_AGENT: "", MINDSTONE_GUARD_TIMEOUT_MS: "1000" });
const small = await startManager("small", BASE + 93, { MINDSTONE_SANDBOX_MAX_RUNNING: "2" });
// Every network map write waits 150 ms between its temporary file and the rename, so writes that aren't one at a time
// overlap for certain.
const paced = await startManager("paced", BASE + 95, {}, { beforeRename: () => sleep(150) });
// S2b: a manager on an injected clock, with room for two.
let clock = 2_000_000_000_000;
// Its sweep timer, kept here instead of set: a row runs it.
let scheduled = {};
const timed = await startManager("timed", BASE + 90, { MINDSTONE_SANDBOX_MAX_RUNNING: "2" }, { now: () => clock, schedule: (fn, ms) => { scheduled = { fn, ms }; } });
// A manager whose guard already has a running sandbox with egress's address when it starts.
const rebuilt = await startManager("rebuilt", BASE + 94, {}, {}, (stub) => {
  stub.add(UA, { labels: { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": stub.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS), "com.mindstone.sandbox.project": "none" } });
});
const { stub, post } = main;
const guardCalls = (s = stub) => s.calls.length;

try {
  check("MG10", "a manager that starts writes the map empty (an entry from before may name a sandbox that is gone)", clearedAtStart.trim() === "{}", clearedAtStart);

  // --- MG1: another path, method, no token, wrong token: refused, the guard never asked. ---
  stub.reset();
  let r = await post(ensureBody(UA), { path: "/v1/other" });
  check("MG1", "another path is refused (404)", r.status === 404, `${r.status}`);
  r = await post(ensureBody(UA), { path: "/v1/sandbox?x=1" });
  check("MG1", "the route with a query is refused (404)", r.status === 404, `${r.status}`);
  r = await post(undefined, { method: "GET" });
  check("MG1", "another method is refused (405)", r.status === 405, `${r.status}`);
  r = await post(ensureBody(UA), { token: null });
  check("MG1", "no token is refused (401)", r.status === 401, `${r.status}`);
  r = await post(ensureBody(UA), { token: TOKEN });
  check("MG1", "a wrong token is refused (401)", r.status === 401, `${r.status}`);
  // The token is checked before the body is read: the gateway's doctor reads 400 as "reachable with the token".
  r = await post(undefined, { token: TOKEN, raw: "" });
  check("MG1", "a wrong token with an empty body is refused 401, never 400 (the token is checked before the body)", r.status === 401, `${r.status}`);
  r = await post(ensureBody(UA), { token: `${MANAGER_TOKEN}x` });
  check("MG1", "the token with a character added is refused (401)", r.status === 401, `${r.status}`);
  // The manager's token file empty, or shorter than 32 characters: nothing is accepted, not even a matching token.
  writeFileSync(tokenFile, "");
  r = await post({ action: "stop", id: UA }, { token: null });
  check("MG1", "an empty token file: a request with no token is refused (401)", r.status === 401, `${r.status}`);
  r = await post({ action: "stop", id: UA }, { token: "" });
  check("MG1", "an empty token file: an empty bearer token is refused (401)", r.status === 401, `${r.status}`);
  writeFileSync(tokenFile, "b".repeat(31));
  r = await post({ action: "stop", id: UA }, { token: "b".repeat(31) });
  check("MG1", "a 31-character token file: the same token is refused (401)", r.status === 401, `${r.status}`);
  writeFileSync(tokenFile, `${MANAGER_TOKEN}\n`);
  check("MG1", "none of them reached the guard", guardCalls() === 0, `${guardCalls()} calls`);

  // --- MG2: unknown key, wrong type, over 8 KB (a retain of 500 and 500 ids fits), not JSON. ---
  stub.reset();
  r = await post({ ...ensureBody(UA), image: "alpine" });
  check("MG2", "an unknown key is refused (400 invalid_request)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), limits: { ...UA_LIMITS, memoryMb: "2048" } });
  check("MG2", "a limit given as a string is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), limits: { ...UA_LIMITS, memoryMb: 2048.5 } });
  check("MG2", "a fractional limit is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), limits: { ...UA_LIMITS, binds: ["/"] } });
  check("MG2", "an unknown key in limits is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), project: "yes" });
  check("MG2", "project as a string is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), maxRunning: 0 });
  check("MG2", "maxRunning 0 is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), tokenSha256: TOKEN.toUpperCase() });
  check("MG2", "an upper-case token hash is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), egressCredential: `${CRED}=` });
  check("MG2", "a 44-character credential is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), egressCredential: "a".repeat(9000) });
  check("MG2", "an ensure over 8 KB is refused (413)", r.status === 413, `${r.status}`);
  const id40 = (i) => `ua-${String(i).padStart(37, "0")}`;
  const ids = Array.from({ length: 500 }, (_, i) => id40(i));
  const IDLE = { configured: 0, users: 30 };
  r = await post({ action: "retain", generation: 1765800000000002, ids, leased: ids, idle: IDLE });
  check("MG2", "a retain of 500 ids and 500 leased, each 40 characters, is accepted", r.status === 200 && r.json?.ok === true && Array.isArray(r.json.removed), `${r.status} ${JSON.stringify(r.json)}`);
  // An accepted retain asks the guard for its list; the refusals below must ask nothing.
  stub.reset();
  r = await post({ action: "retain", generation: 1765800000000003, ids: [...ids, id40(500)], leased: [], idle: IDLE });
  check("MG2", "a retain of 501 ids is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "retain", generation: 1765800000000003, ids: [UA], leased: [], idle: { configured: 0 } });
  check("MG2", "a retain without both idle times is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "retain", generation: 1765800000000003, ids: [UA], leased: [], idle: { configured: 0, users: 10081 } });
  check("MG2", "a retain with an idle time over a week is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "retain", generation: 1, ids: [UA], leased: [UA2], idle: IDLE });
  check("MG2", "a retain whose leased isn't a subset of ids is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post(undefined, { raw: JSON.stringify({ action: "retain", generation: 1, ids: [], leased: [] }).replace("]}", `],"pad":"${"x".repeat(70000)}"}`) });
  check("MG2", "any body over 64 KB is refused (413)", r.status === 413, `${r.status}`);
  r = await post(undefined, { raw: "{\"action\":\"ensure\"," });
  check("MG2", "a body that isn't JSON is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post(undefined, { raw: "[]" });
  check("MG2", "a JSON list is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "start", id: UA });
  check("MG2", "an unknown action is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  check("MG2", "none of them reached the guard", guardCalls() === 0, `${guardCalls()} calls`);

  // --- MG3: a key from another action. ---
  stub.reset();
  r = await post({ action: "stop", id: UA, limits: UA_LIMITS });
  check("MG3", "stop with limits is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ ...ensureBody(UA), ids: [UA] });
  check("MG3", "ensure with ids is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "remove", id: UA, generation: 1 });
  check("MG3", "remove with generation is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post({ action: "retain", generation: 1, ids: [], leased: [], idle: { configured: 0, users: 30 }, id: UA });
  check("MG3", "retain with id is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  const { generation: _g, ...noGeneration } = ensureBody(UA);
  r = await post(noGeneration);
  check("MG3", "ensure without generation is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  check("MG3", "none of them reached the guard", guardCalls() === 0, `${guardCalls()} calls`);

  // --- MG4: the id table (R9), each refused before any guard call. ---
  stub.reset();
  const badIds = ["ua-", "ua-A1", "UA-x", "ua-x/..", "default", "ca-xyz", `ca-${"a".repeat(19)}`, `ca-${"a".repeat(21)}`, `ua-${"a".repeat(38)}`, " ua-abc", "ua-abc\n", "ca-8B7BF71D41EEEF49E327"];
  for (const bad of badIds) {
    r = await post({ action: "stop", id: bad });
    check("MG4", `the id ${JSON.stringify(bad)} is refused (400 invalid_id)`, r.status === 400 && r.json?.error === "invalid_id", JSON.stringify(r.json));
  }
  r = await post(ensureBody(`ua-${"a".repeat(38)}`));
  check("MG4", "an ensure for a 41-character ua- id is refused (400 invalid_id)", r.status === 400 && r.json?.error === "invalid_id", JSON.stringify(r.json));
  check("MG4", "none of them reached the guard", guardCalls() === 0, `${guardCalls()} calls`);
  r = await post(ensureBody(`ua-${"a".repeat(37)}`));
  check("MG4", "a 40-character ua- id is accepted", r.status === 200 && r.json?.ok === true, JSON.stringify(r.json));
  r = await post({ ...ensureBody(CA), limits: clone(PA_LIMITS) });
  check("MG4", "a ca- id is accepted", r.status === 200 && r.json?.ok === true && r.json.address === `sbx-${CA}`, JSON.stringify(r.json));
  await post({ action: "remove", id: `ua-${"a".repeat(37)}` });
  await post({ action: "remove", id: CA });

  // --- MG5: limits over a ceiling, refused (never capped) before any guard call. ---
  stub.reset();
  for (const [name, value] of [["memoryMb", 4096], ["cpus", 3], ["pids", 1024], ["workspaceMb", 1100]]) {
    r = await post(ensureBody(UA, { limits: { ...UA_LIMITS, [name]: value } }));
    check("MG5", `${name} ${value} over the host's ceiling is refused (422 over_ceiling)`, r.status === 422 && r.json?.error === "over_ceiling", JSON.stringify(r.json));
  }
  r = await post(ensureBody(UA, { limits: { ...UA_LIMITS, commandTimeoutSeconds: 1801 } }));
  check("MG5", "a command timeout over 1800 is refused (400: the guard schema's maximum)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  r = await post(ensureBody(UA, { limits: { ...UA_LIMITS, memoryMb: 512 } }));
  check("MG5", "memory under the guard schema's minimum is refused (400)", r.status === 400 && r.json?.error === "invalid_request", JSON.stringify(r.json));
  check("MG5", "none of them reached the guard", guardCalls() === 0, `${guardCalls()} calls`);

  // --- MG6, MG7: the same sandbox is kept; a new token hash, image or limits recreate it (R16). ---
  stub.reset();
  r = await post(ensureBody(UA));
  const order = stub.calls.map((c) => c.call).join(",");
  check("MG6", "a first ensure asks state, list, list, createNetwork, connect, createContainer, start, in that order", order === "state,list,list,createNetwork,connect,createContainer,start", order);
  check("MG6", "a first ensure answers started, at sbx-<id>", r.status === 200 && r.json?.started === true && r.json.address === `sbx-${UA}` && r.json.id === UA, JSON.stringify(r.json));
  stub.reset();
  r = await post(ensureBody(UA));
  check("MG6", "the same token hash, image and limits: kept, nothing created or removed", r.status === 200 && r.json?.started === false && stub.named("createContainer").length === 0 && stub.named("remove").length === 0, JSON.stringify(r.json));
  stub.reset();
  r = await post(ensureBody(UA, { tokenSha256: TOKEN2 }));
  const [box] = [...stub.containers.values()].filter((c) => c.labels["com.mindstone.sandbox.id"] === UA);
  check("MG6", "a new token hash removes the sandbox and creates it again", r.json?.started === true && stub.named("remove").length === 1 && stub.named("createContainer").length === 1 && box?.labels["com.mindstone.sandbox.token"] === TOKEN2, JSON.stringify(r.json));
  stub.reset();
  r = await post(ensureBody(UA, { tokenSha256: TOKEN2, limits: { ...UA_LIMITS, cpus: 2 } }));
  check("MG7", "new limits remove the sandbox and create it again", r.json?.started === true && stub.named("remove").length === 1 && stub.named("createContainer").length === 1, JSON.stringify(r.json));
  stub.reset();
  stub.knobs.imageId = `sha256:${"c".repeat(64)}`;
  r = await post(ensureBody(UA, { tokenSha256: TOKEN2, limits: { ...UA_LIMITS, cpus: 2 } }));
  check("MG7", "another image (the guard's state) removes the sandbox and creates it again", r.json?.started === true && stub.named("remove").length === 1 && stub.named("createContainer").length === 1, JSON.stringify(r.json));
  stub.knobs.imageId = `sha256:${"b".repeat(64)}`;
  await post({ action: "remove", id: UA });

  // --- MG7 (contract version 3): the project folder a running sandbox was made with is compared too. ---
  stub.reset();
  const paBody = (over = {}) => ensureBody(PA, { project: true, limits: clone(PA_LIMITS), ...over });
  const paBox = () => [...stub.containers.values()].find((c) => c.labels["com.mindstone.sandbox.id"] === PA);
  r = await post(paBody());
  const firstPa = paBox();
  r = await post(paBody());
  check("MG7", "the same project folder: kept, not created again", r.json?.started === false && stub.named("createContainer").length === 1 && paBox()?.engineId === firstPa?.engineId, JSON.stringify(r.json));
  stub.knobs.projectId = "native-linux:2049:999999";
  stub.reset();
  r = await post(paBody());
  check("MG7", "folder A, then B approved: created again, with B's folder and not A's", r.json?.started === true && stub.named("remove").length === 1 && stub.named("createContainer").length === 1 && paBox()?.labels["com.mindstone.sandbox.project"] === "native-linux:2049:999999" && paBox()?.engineId !== firstPa?.engineId, JSON.stringify(r.json));
  stub.reset();
  r = await post(paBody({ project: false }));
  check("MG7", "the project agent, then project false: created again, with no project folder", r.json?.started === true && stub.named("remove").length === 1 && stub.named("createContainer").at(-1)?.spec?.project === false && paBox()?.labels["com.mindstone.sandbox.project"] === "none", JSON.stringify(r.json));
  stub.reset();
  r = await post(paBody());
  check("MG7", "project false, then the project agent again: created again, with the folder", r.json?.started === true && stub.named("remove").length === 1 && paBox()?.labels["com.mindstone.sandbox.project"] === "native-linux:2049:999999", JSON.stringify(r.json));
  stub.knobs.projectId = "native-linux:2049:131074";
  await post({ action: "remove", id: PA });
  stub.reset();
  stub.add(UA3, { labels: { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": stub.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS) } });
  r = await post(ensureBody(UA3));
  check("MG7", "a running sandbox with no project label (made before version 3) is created again", r.json?.started === true && stub.named("remove").length === 1, JSON.stringify(r.json));
  await post({ action: "remove", id: UA3 });

  // --- MG8: the project folder only for the agent the host approved, and only when it did (R10, R29). ---
  stub.reset();
  r = await post(ensureBody(UA, { project: true, limits: clone(PA_LIMITS) }));
  check("MG8", "project for a ua- id is refused (422 project_not_allowed)", r.status === 422 && r.json?.error === "project_not_allowed", JSON.stringify(r.json));
  r = await post(ensureBody(CA, { project: true, limits: clone(PA_LIMITS) }));
  check("MG8", "project for a second ca- id is refused (422 project_not_allowed)", r.status === 422 && r.json?.error === "project_not_allowed", JSON.stringify(r.json));
  // A1 (#396 S5b): the refusal says what to do when the approved agent is the default agent by another name.
  check("MG8", "the project_not_allowed refusal says to re-run the installer with --project-agent default", r.json?.detail === "the project folder is mounted only for the agent the host approved (MINDSTONE_PROJECT_AGENT); if that agent is the default agent by another name, re-run the installer with --project-agent default", JSON.stringify(r.json));
  check("MG8", "neither reached the guard", guardCalls() === 0, `${guardCalls()} calls`);
  noProject.stub.reset();
  r = await noProject.post(ensureBody(PA, { project: true, limits: clone(PA_LIMITS) }));
  check("MG8", "project for the project agent without a host approval is refused (422 project_not_allowed)", r.status === 422 && r.json?.error === "project_not_allowed" && noProject.stub.calls.length === 0, JSON.stringify(r.json));
  r = await post(ensureBody(PA, { project: true, limits: clone(PA_LIMITS) }));
  const paSpec = stub.named("createContainer").at(-1)?.spec;
  check("MG8", "project for the agent the host approved is asked of the guard", r.status === 200 && paSpec?.project === true, JSON.stringify(r.json));
  r = await post(ensureBody(CA, { limits: clone(PA_LIMITS) }));
  check("MG8", "a second ca- id without project is accepted, and asks no project", r.status === 200 && stub.named("createContainer").at(-1)?.spec?.project === false, JSON.stringify(r.json));
  await post({ action: "remove", id: PA });
  await post({ action: "remove", id: CA });

  // --- MG9: a failed step removes only what the request made, found by the engine ids it got back. ---
  for (const step of ["createContainer", "start", "connect"]) {
    stub.reset();
    stub.knobs.refuse.set(step, { error: "engine_error", detail: `the ${step} failed (stub)` });
    r = await post(ensureBody(UA2));
    stub.knobs.refuse.delete(step);
    const left = [...stub.containers.values(), ...stub.networks.values()].filter((o) => o.labels["com.mindstone.sandbox.id"] === UA2);
    check("MG9", `a failed ${step}: the ensure fails, and what it made is removed`, r.status === 502 && left.length === 0 && stub.named("remove").length === 1, `${r.status} ${JSON.stringify(r.json)} left ${left.length}`);
  }
  stub.reset();
  stub.knobs.refuse.set("createNetwork", { error: "engine_error", detail: "the network create failed (stub)" });
  r = await post(ensureBody(UA2));
  stub.knobs.refuse.delete("createNetwork");
  check("MG9", "a failed createNetwork: nothing was made, nothing is removed", r.status === 502 && stub.named("remove").length === 0, `${r.status} ${JSON.stringify(r.json)}`);
  stub.reset();
  stub.knobs.refuse.set("connect", { error: "engine_error", detail: "the connect failed (stub)" });
  stub.knobs.delay.set("connect", 600);
  const pending = post(ensureBody(UA2));
  await sleep(150);
  const foreign = stub.add(UA2, { network: false });
  r = await pending;
  stub.knobs.refuse.delete("connect");
  stub.knobs.delay.delete("connect");
  check("MG9", "an object for the id that the request didn't make: nothing is removed, and the answer says why", r.status === 502 && stub.named("remove").length === 0 && stub.containers.has(foreign.engineId) && /didn't make/.test(r.json?.detail ?? ""), `${r.status} ${JSON.stringify(r.json)}`);
  stub.containers.delete(foreign.engineId);
  for (const n of [...stub.networks.values()]) if (n.labels["com.mindstone.sandbox.id"] === UA2) stub.networks.delete(n.engineId);

  // --- MG10: the egress proxy's network map, written on ensure and removed before a removal answers. ---
  stub.reset();
  r = await post(ensureBody(UA));
  const a = [...stub.networks.values()].find((n) => n.labels["com.mindstone.sandbox.id"] === UA);
  check("MG10", "an ensure maps egress's address on the sandbox's network to its id", r.json?.egress === true && main.map()[a.egressAddress] === UA, JSON.stringify(main.map()));
  await post(ensureBody(UA2));
  const b = [...stub.networks.values()].find((n) => n.labels["com.mindstone.sandbox.id"] === UA2);
  check("MG10", "a second sandbox gets its own entry", main.map()[b.egressAddress] === UA2 && main.map()[a.egressAddress] === UA && Object.keys(main.map()).length === 2, JSON.stringify(main.map()));
  r = await post({ action: "remove", id: UA });
  check("MG10", "remove drops the entry before it answers", r.json?.removed === true && !(a.egressAddress in main.map()) && main.map()[b.egressAddress] === UA2, JSON.stringify(main.map()));
  r = await post({ action: "stop", id: UA2 });
  check("MG10", "stop drops the entry before it answers", r.json?.stopped === true && Object.keys(main.map()).length === 0, JSON.stringify(main.map()));
  r = await post({ action: "remove", id: UA2 });
  check("MG10", "a second remove is fine, and says nothing was removed", r.status === 200 && r.json?.removed === false, JSON.stringify(r.json));
  stub.knobs.egress = "none";
  r = await post(ensureBody(UA));
  check("MG10", "no address from the guard: the sandbox isn't mapped, and the answer says why", r.status === 200 && r.json?.egress === false && /no egress address/.test(r.json?.egressReason ?? "") && Object.keys(main.map()).length === 0, JSON.stringify(r.json));
  await post({ action: "remove", id: UA });
  stub.knobs.egress = "outside";
  r = await post(ensureBody(UA));
  check("MG10", "an address outside the network's subnet isn't mapped, and the answer says why", r.json?.egress === false && /isn't inside/.test(r.json?.egressReason ?? "") && Object.keys(main.map()).length === 0, JSON.stringify(r.json));
  await post({ action: "remove", id: UA });
  stub.knobs.egress = "same";
  await post(ensureBody(UA));
  r = await post(ensureBody(UA2));
  check("MG10", "an address already mapped to another sandbox is refused, never overwritten", r.json?.egress === false && /already mapped/.test(r.json?.egressReason ?? "") && main.map()["10.200.0.2"] === UA, `${JSON.stringify(r.json)} ${JSON.stringify(main.map())}`);
  await post({ action: "remove", id: UA });
  await post({ action: "remove", id: UA2 });
  stub.knobs.egress = "normal";
  stub.reset();
  const kept = stub.add(UA3, { labels: { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": stub.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS), "com.mindstone.sandbox.project": "none" } });
  r = await post(ensureBody(UA3));
  const keptNet = stub.networks.get(kept.networkId);
  check("MG10", "a running, current sandbox the map doesn't have yet is mapped from the guard's list", r.json?.started === false && main.map()[keptNet.egressAddress] === UA3, `${JSON.stringify(r.json)} ${JSON.stringify(main.map())}`);
  await post({ action: "remove", id: UA3 });

  stub.reset();
  r = await post(ensureBody(UA));
  const moved = [...stub.networks.values()].find((n) => n.labels["com.mindstone.sandbox.id"] === UA);
  const before = moved.egressAddress;
  Object.assign(moved, { egressAddress: "10.251.0.2", networkSubnet: "10.251.0.0/24" });
  r = await post(ensureBody(UA));
  check("MG10", "a current sandbox mapped at an address its network no longer gives is mapped again at the new one", r.json?.started === false && r.json?.egress === true && main.map()["10.251.0.2"] === UA && !(before in main.map()), JSON.stringify(main.map()));
  stub.knobs.refuse.set("remove", { error: "engine_error", detail: "the remove failed (stub)" });
  r = await post({ action: "remove", id: UA });
  stub.knobs.refuse.delete("remove");
  check("MG10", "a removal the guard refuses still leaves nothing mapped for the id (egress is cut first)", r.status === 502 && !Object.values(main.map()).includes(UA), `${r.status} ${JSON.stringify(main.map())}`);
  await post({ action: "remove", id: UA });

  // Writes of the map one at a time, each whole: ensures and removals of different ids at once.
  const trio = [UA, UA2, UA3];
  const mapFile = join(WORK, "paced-networks.json");
  const starts = await Promise.all(trio.map((id) => paced.post(ensureBody(id))));
  const want = Object.fromEntries([...paced.stub.networks.values()].map((n) => [n.egressAddress, n.labels["com.mindstone.sandbox.id"]]));
  let onDisk;
  try { onDisk = JSON.parse(readFileSync(mapFile, "utf8")); } catch (error) { onDisk = `not JSON: ${error.message}`; }
  check("MG10", "three ensures of different ids at once: the map holds all three, as one whole file", starts.every((x) => x.json?.egress === true) && JSON.stringify(onDisk) === JSON.stringify(Object.fromEntries(Object.entries(want).sort())), `${JSON.stringify(onDisk)} want ${JSON.stringify(want)}`);
  const ends = await Promise.all([paced.post({ action: "remove", id: UA }), paced.post({ action: "stop", id: UA2 })]);
  try { onDisk = JSON.parse(readFileSync(mapFile, "utf8")); } catch (error) { onDisk = `not JSON: ${error.message}`; }
  check("MG10", "two removals at once: the map holds only the third, and each answered after its write", ends.every((x) => x.status === 200) && Object.values(onDisk).join() === UA3 && Object.keys(onDisk).length === 1, JSON.stringify(onDisk));
  check("MG10", "no temporary map file is left behind", readdirSync(WORK).filter((f) => f.startsWith(".networks.json.")).length === 0, readdirSync(WORK).join(" "));
  await paced.post({ action: "remove", id: UA3 });

  // --- MG11: two ensures for one id at once: one container, both answered ok. ---
  stub.reset();
  stub.knobs.delay.set("createContainer", 200);
  const [one, two] = await Promise.all([post(ensureBody(UA)), post(ensureBody(UA))]);
  stub.knobs.delay.delete("createContainer");
  check("MG11", "two ensures for one id at once: one container made, both answered ok", one.json?.ok === true && two.json?.ok === true && stub.named("createContainer").length === 1 && [one.json.started, two.json.started].sort().join() === "false,true", `${JSON.stringify(one.json)} ${JSON.stringify(two.json)} creates ${stub.named("createContainer").length}`);
  await post({ action: "remove", id: UA });

  // --- MG12: an exited container is removed with its network and created again, never restarted. ---
  stub.reset();
  const old = stub.add(UA, { state: "exited", labels: { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": stub.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS), "com.mindstone.sandbox.project": "none" } });
  r = await post(ensureBody(UA));
  const mine = [...stub.containers.values()].filter((c) => c.labels["com.mindstone.sandbox.id"] === UA);
  check("MG12", "an exited container and its network are removed, then created again (never restarted)", r.json?.started === true && stub.named("remove").length === 1 && !stub.containers.has(old.engineId) && !stub.networks.has(old.networkId) && mine.length === 1 && mine[0].state === "running", JSON.stringify(r.json));
  await post({ action: "remove", id: UA });
  stub.reset();
  stub.add(UA, { state: "running", labels: { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": stub.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS), "com.mindstone.sandbox.project": "none" }, network: false });
  r = await post(ensureBody(UA));
  check("MG12", "a running container without its network is created again", r.json?.started === true && stub.named("remove").length === 1, JSON.stringify(r.json));
  await post({ action: "remove", id: UA });

  // --- MG13: the memory rule (limits_inconsistent), the same at the edge as the guard's. ---
  stub.reset();
  r = await post(ensureBody(UA, { limits: { ...UA_LIMITS, memoryMb: 1536 } }));
  check("MG13", "a 1 GB workspace in 1.5 GB of memory is refused (422 limits_inconsistent)", r.status === 422 && r.json?.error === "limits_inconsistent", JSON.stringify(r.json));
  r = await post(ensureBody(PA, { project: true, limits: { ...PA_LIMITS, workspaceMb: 1024 } }));
  check("MG13", "the project agent with a 1 GB workspace and 1 GB of scratch in 2 GB is refused (422 limits_inconsistent)", r.status === 422 && r.json?.error === "limits_inconsistent", JSON.stringify(r.json));
  check("MG13", "neither reached the guard", guardCalls() === 0, `${guardCalls()} calls`);
  r = await post(ensureBody(UA, { limits: { ...UA_LIMITS, memoryMb: 1856 } }));
  check("MG13", "exactly at the rule's edge (1024 + 512 + 64 + 256 = 1856) is accepted", r.status === 200 && r.json?.ok === true, JSON.stringify(r.json));
  await post({ action: "remove", id: UA });
  const { config: guardConfig } = loadGuardConfig({ MINDSTONE_SANDBOX_MEMORY: "2g", MINDSTONE_SANDBOX_CPUS: "2", MINDSTONE_SANDBOX_PIDS: "512", MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g", MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g", MINDSTONE_PROJECT_DIR: "/srv/p", MINDSTONE_PROJECT_ID: "native-linux:1:2", MINDSTONE_PROJECT_AGENT: "default" });
  let disagree = "";
  for (const memoryMb of [1024, 1855, 1856, 1857, 1919, 1920, 2048]) {
    for (const workspaceMb of [64, 1024]) {
      for (const project of [false, true]) {
        const limits = { memoryMb, cpus: 1, pids: 256, workspaceMb, commandTimeoutSeconds: 300 };
        let guardSays = "";
        try { assertSpec(guardConfig, PA, { limits, tokenSha256: TOKEN, egressCredential: CRED, project }); } catch (error) { guardSays = error instanceof GuardError ? error.code : "error"; }
        const managerSays = memoryRuleProblem(limits, project, main.config.scratchMb) ? "limits_inconsistent" : "";
        if (managerSays !== guardSays) disagree += ` ${memoryMb}/${workspaceMb}/${project}: manager ${managerSays || "ok"}, guard ${guardSays || "ok"};`;
      }
    }
  }
  check("MG13", "the manager's memory rule and the guard's agree at and around the edge", disagree === "", disagree);

  // --- MG14: the ca- test vector, as the manager computes it. ---
  const vector = JSON.parse(readFileSync(join(ROOT, "sandbox/control/ca-test-vector.json"), "utf8")).vectors;
  for (const { configuredId, sandboxId } of vector) {
    const { config } = loadManagerConfig({ MINDSTONE_PROJECT_AGENT: configuredId });
    check("MG14", `the project agent ${configuredId} is ${sandboxId} to the manager`, config.projectAgentSandboxId === sandboxId, config.projectAgentSandboxId);
  }
  check("MG14", "the vector's ids are the ones this smoke uses", PA === vector[0].sandboxId && CA === vector[1].sandboxId, `${PA} ${CA}`);

  // --- MGC (S2a's capacity): at min(maxRunning, ceiling) an ensure answers all_busy and starts nothing. ---
  stub.reset();
  await post(ensureBody(UA, { maxRunning: 2 }));
  await post(ensureBody(UA2, { maxRunning: 2 }));
  stub.reset();
  r = await post(ensureBody(UA3, { maxRunning: 2 }));
  check("MGC", "at maxRunning, an ensure answers all_busy (409) and creates nothing", r.status === 409 && r.json?.error === "all_busy" && stub.named("createNetwork").length === 0, JSON.stringify(r.json));
  r = await post(ensureBody(UA, { maxRunning: 2 }));
  check("MGC", "an id already running is still answered at the cap", r.status === 200 && r.json?.started === false, JSON.stringify(r.json));
  await post({ action: "remove", id: UA });
  await post({ action: "remove", id: UA2 });
  await small.post(ensureBody(UA, { maxRunning: 8 }));
  await small.post(ensureBody(UA2, { maxRunning: 8 }));
  r = await small.post(ensureBody(UA3, { maxRunning: 8 }));
  check("MGC", "the host's ceiling wins over a higher maxRunning (all_busy at 2 of 8)", r.status === 409 && r.json?.error === "all_busy", JSON.stringify(r.json));
  await small.post({ action: "remove", id: UA });
  await small.post({ action: "remove", id: UA2 });
  small.stub.reset();
  small.stub.knobs.delay.set("start", 200);
  // Every capacity list arrives 100 ms late, so all three requests reach the capacity step before any list returns.
  small.stub.knobs.delayAfter.set("list", 100);
  const three = await Promise.all([UA, UA2, UA3].map((id) => small.post(ensureBody(id, { maxRunning: 8 }))));
  small.stub.knobs.delay.delete("start");
  small.stub.knobs.delayAfter.delete("list");
  const answered = three.map((x) => (x.json?.ok ? "ok" : x.json?.error)).sort().join();
  check("MGC", "three ensures at once with room for two: two start, one answers all_busy, never three running", answered === "all_busy,ok,ok" && small.stub.maxRunning <= 2, `${answered}, at most ${small.stub.maxRunning} running`);
  for (const id of [UA, UA2, UA3]) await small.post({ action: "remove", id });
  small.stub.reset();
  // The second request's list is read while the first is still creating (createNetwork waits 50 ms), and arrives 300
  // ms later, after the first has started and stopped counting itself as starting.
  small.stub.knobs.delayAfter.set("list", 300);
  small.stub.knobs.delay.set("createNetwork", 50);
  const pair = await Promise.all([UA, UA2].map((id) => small.post(ensureBody(id, { maxRunning: 1 }))));
  small.stub.knobs.delayAfter.delete("list");
  small.stub.knobs.delay.delete("createNetwork");
  const pairAnswered = pair.map((x) => (x.json?.ok ? "ok" : x.json?.error)).sort().join();
  check("MGC", "a request that finishes while another's list is read is still counted (room for one: one starts)", pairAnswered === "all_busy,ok" && small.stub.maxRunning <= 1, `${pairAnswered}, at most ${small.stub.maxRunning} running`);
  for (const id of [UA, UA2]) await small.post({ action: "remove", id });
  stub.reset();
  stub.knobs.refuse.set("createNetwork", { error: "over_ceiling", detail: "16 sandbox networks, and the host's ceiling is 16" });
  r = await post(ensureBody(UA));
  stub.knobs.refuse.delete("createNetwork");
  check("MGC", "the guard's own network ceiling is answered all_busy (409)", r.status === 409 && r.json?.error === "all_busy", JSON.stringify(r.json));
  noProject.stub.knobs.delay.set("state", 1500);
  r = await noProject.post(ensureBody(UA));
  noProject.stub.knobs.delay.delete("state");
  check("MG6", "a guard that doesn't answer within its time: 504 guard_timeout", r.status === 504 && r.json?.error === "guard_timeout", `${r.status} ${JSON.stringify(r.json)}`);

  // --- The guard's refusals and state keep their meaning. ---
  stub.reset();
  stub.knobs.serving = false;
  r = await post(ensureBody(UA));
  stub.knobs.serving = true;
  check("MG6", "a guard that doesn't serve: 503 engine_unsupported, nothing created", r.status === 503 && r.json?.error === "engine_unsupported" && stub.named("createNetwork").length === 0, JSON.stringify(r.json));
  stub.reset();
  const pinned = stub.knobs.imageId;
  stub.knobs.imageId = undefined;
  r = await post(ensureBody(UA));
  stub.knobs.imageId = pinned;
  check("MG6", "a guard whose state gives no image id: 503 engine_unsupported, nothing created", r.status === 503 && r.json?.error === "engine_unsupported" && stub.named("createNetwork").length === 0, JSON.stringify(r.json));
  stub.reset();
  stub.knobs.refuse.set("createContainer", { error: "over_ceiling", detail: "over the guard's own ceiling (stub)" });
  r = await post(ensureBody(UA));
  stub.knobs.refuse.delete("createContainer");
  check("MG5", "the guard's own over_ceiling is answered 422 over_ceiling", r.status === 422 && r.json?.error === "over_ceiling", JSON.stringify(r.json));

  // --- S2b: leases, the start-up hold, retain, capacity with eviction, idle stop and the sweep (an injected clock). ---
  {
    const MIN = 60_000;
    const T = timed.stub;
    const tpost = timed.post;
    const tm = timed.manager;
    const IDLE = { configured: 0, users: 30 };
    const retainBody = (generation, keep, leasedIds = [], idle = IDLE) => ({ action: "retain", generation, ids: keep, leased: leasedIds, idle });
    const runningIds = () => [...T.containers.values()].filter((c) => c.state === "running").map((c) => c.labels["com.mindstone.sandbox.id"]).sort();
    const current = { "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": T.knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(UA_LIMITS), "com.mindstone.sandbox.project": "none" };
    const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

    // RC7, RC3: after a manager start with sandboxes in use, nothing is removed before the first retain. The guard
    // also has a network with no container (UA4) and a stopped sandbox (UA5), which the sweep removes once the hold ends.
    T.add(UA, { labels: current });
    T.add(UA2, { labels: current });
    T.add(UA4, { labels: current });
    for (const c of [...T.containers.values()]) if (c.labels["com.mindstone.sandbox.id"] === UA4) T.containers.delete(c.engineId);
    T.add(UA5, { labels: current, state: "exited" });
    T.reset();
    let swept = await tm.sweep();
    check("RC3", "the sweep removes nothing before the first retain (the start-up hold), not even a network with no container or a stopped sandbox", swept.length === 0 && T.named("remove").length === 0 && T.named("list").length >= 1, JSON.stringify(swept));
    await tpost({ action: "remove", id: UA4 });
    await tpost({ action: "remove", id: UA5 });
    T.reset();
    r = await tpost(ensureBody(UA3, { maxRunning: 2 }));
    check("RC7", "after a manager start with sandboxes in use, an ensure at the cap answers all_busy before the first retain, and nothing is evicted", r.status === 409 && r.json?.error === "all_busy" && T.named("remove").length === 0 && same(runningIds(), [UA, UA2].sort()), JSON.stringify(r.json));

    // RC8: a retain not above the last applied changes nothing.
    clock += 7 * MIN;
    r = await tpost(retainBody(10, [UA, UA2], [UA]));
    check("RC8", "a first retain is applied (200)", r.status === 200 && same(r.json?.removed, []), JSON.stringify(r.json));
    T.reset();
    r = await tpost(retainBody(10, [UA], []));
    const stale = r;
    r = await tpost(retainBody(9, [], []));
    check("RC8", "a retain with the same or an older generation answers 409 stale and changes nothing", stale.status === 409 && stale.json?.error === "stale" && r.status === 409 && T.named("remove").length === 0 && same(runningIds(), [UA, UA2].sort()) && tm.leased(UA), `${stale.status} ${r.status}`);

    // RC2: a retain removes this install's sandboxes it doesn't keep.
    r = await tpost(retainBody(11, [UA], [UA]));
    check("RC2", "a retain removes every sandbox it doesn't keep, and says which", r.status === 200 && same(r.json?.removed, [UA2]) && same(runningIds(), [UA]), JSON.stringify(r.json));

    // RC6: a retain built before a new agent's first ensure, and delivered after it, leaves the new sandbox running.
    r = await tpost(ensureBody(UA3, { maxRunning: 2, generation: 12 }));
    const made3 = r;
    // Its ensure mark runs out first, so only the generation rule can keep it.
    clock += 4 * MIN;
    r = await tpost(retainBody(12, [UA], [UA]));
    check("RC6", "a retain built before a new agent's first ensure and delivered after it leaves the new sandbox running", made3.json?.started === true && r.status === 200 && same(r.json?.removed, []) && same(runningIds(), [UA, UA3].sort()), `${JSON.stringify(made3.json)} ${JSON.stringify(r.json)}`);

    // CAP1: at the cap, the least recently used unleased sandbox is removed, and never one more than the cap runs.
    clock += 4 * MIN;
    await tpost(retainBody(13, [UA, UA3], []));
    T.reset();
    T.knobs.delay.set("remove", 300);
    r = await tpost(ensureBody(UA2, { maxRunning: 2, generation: 13 }));
    T.knobs.delay.delete("remove");
    // UA3 was last used at its ensure, UA later (retain 12 listed it as leased): UA3 is the least recently used.
    check("CAP1", "at the cap, the least recently used unleased sandbox is removed and the new one starts, never above the cap", r.json?.started === true && same(runningIds(), [UA, UA2].sort()) && T.maxRunning <= 2, `${JSON.stringify(r.json)} running ${runningIds()} at most ${T.maxRunning}`);
    // CAP1: a victim the guard won't remove isn't chosen again: one removal asked, then all_busy. Raced against 3
    // seconds, since choosing it again would never end.
    T.reset();
    T.knobs.refuse.set("remove", { error: "engine_error", detail: "the remove failed (stub)" });
    const refusedVictim = await Promise.race([tpost(ensureBody(UA3, { maxRunning: 2, generation: 13 })), sleep(3000).then(() => ({ status: 0, json: { error: "no answer in 3 seconds" } }))]);
    T.knobs.refuse.delete("remove");
    check("CAP1", "a victim the guard won't remove isn't chosen again: one removal asked, then all_busy", refusedVictim.status === 409 && refusedVictim.json?.error === "all_busy" && T.named("remove").length === 1 && same(runningIds(), [UA, UA2].sort()), `${JSON.stringify(refusedVictim.json)} ${T.named("remove").length} removals`);

    // CAP3: a leased sandbox is never evicted, even when it is the least recently used; the unleased one goes.
    clock += 4 * MIN;
    await tpost(retainBody(14, [UA2, UA3, UA], [UA]));
    // A minute later, so UA (used at the retain) is the least recently used, and only its lease keeps it.
    clock += 1 * MIN;
    await tpost(ensureBody(UA2, { maxRunning: 2, generation: 14 }));
    clock += 4 * MIN;
    r = await tpost(ensureBody(UA3, { maxRunning: 2, generation: 14 }));
    check("CAP3", "a leased sandbox is never evicted: the unleased one goes instead", r.json?.started === true && same(runningIds(), [UA, UA3].sort()), `${JSON.stringify(r.json)} running ${runningIds()}`);

    // CAP2: none unleased: all_busy.
    await tpost(retainBody(15, [UA, UA2, UA3], [UA, UA3]));
    T.reset();
    r = await tpost(ensureBody(UA2, { maxRunning: 2, generation: 15 }));
    check("CAP2", "at the cap with every running sandbox leased, all_busy (409), and nothing removed", r.status === 409 && r.json?.error === "all_busy" && T.named("remove").length === 0 && same(runningIds(), [UA, UA3].sort()), JSON.stringify(r.json));
    // An all_busy answer releases only its own ensure's lease. A second ensure for the id arrives while the first is
    // deciding (the guard's list is slow), at the same clock time, so its mark is the same value as the first's.
    T.knobs.delay.set("list", 200);
    const firstAsk = tpost(ensureBody(UA2, { maxRunning: 2, generation: 15 }));
    await sleep(100);
    const secondAsk = tpost(ensureBody(UA2, { maxRunning: 2, generation: 15 }));
    const firstAnswer = await firstAsk;
    const heldWhileWaiting = tm.leased(UA2);
    const secondAnswer = await secondAsk;
    T.knobs.delay.delete("list");
    check("CAP2", "an all_busy answer releases only its own ensure's lease: a later ensure for the id, still waiting, keeps its own until it is answered", firstAnswer.json?.error === "all_busy" && heldWhileWaiting && secondAnswer.json?.error === "all_busy" && !tm.leased(UA2), `${JSON.stringify(firstAnswer.json)} held ${heldWhileWaiting} ${JSON.stringify(secondAnswer.json)} after ${tm.leased(UA2)}`);

    // CAP6: an id ensured after a retain was built isn't evicted by a capacity decision that follows. The retain
    // leases the other one, so the only one a request's snapshot of the retain would leave unleased is the new one.
    clock += 4 * MIN;
    await tpost(retainBody(16, [UA, UA2, UA3], [UA3]));
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 16 }));
    T.reset();
    r = await tpost(ensureBody(UA2, { maxRunning: 2, generation: 16 }));
    check("CAP6", "an id ensured after the last retain isn't evicted by the capacity decision that follows (all_busy instead)", r.status === 409 && r.json?.error === "all_busy" && T.named("remove").length === 0 && same(runningIds(), [UA, UA3].sort()), `${JSON.stringify(r.json)} running ${runningIds()}`);

    // CAP7: an eviction decided while the victim's own ensure waits in the victim's queue doesn't remove it; the
    // request that chose it decides again (here: all_busy), and never more than the cap run.
    clock += 4 * MIN;
    await tpost(retainBody(17, [UA, UA3, UA2], [UA]));
    T.reset();
    let openGate;
    const gate = new Promise((resolveGate) => { openGate = resolveGate; });
    tm.inQueue(UA3, () => gate);
    const chooser = tpost(ensureBody(UA2, { maxRunning: 2, generation: 17 }));
    await sleep(150);
    const victimsOwn = tpost(ensureBody(UA3, { maxRunning: 2, generation: 17 }));
    await sleep(150);
    openGate();
    const [chose, own] = await Promise.all([chooser, victimsOwn]);
    check("CAP7", "an eviction decided while the victim's own ensure waits in its queue doesn't remove it; the chooser decides again (all_busy), never above the cap", chose.status === 409 && chose.json?.error === "all_busy" && own.json?.ok === true && own.json.started === false && T.named("remove").length === 0 && same(runningIds(), [UA, UA3].sort()) && T.maxRunning <= 2, `${JSON.stringify(chose.json)} ${JSON.stringify(own.json)} running ${runningIds()}`);

    // RC1, RC1c: an unleased sandbox idle past its idle time is stopped; a configured agent's (never) isn't.
    await tpost({ action: "remove", id: UA2 });
    await tpost({ action: "remove", id: UA3 });
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 18 }));
    await tpost(ensureBody(CA, { maxRunning: 2, generation: 18, limits: clone(PA_LIMITS) }));
    await tpost(retainBody(18, [UA, CA], []));
    clock += 40 * MIN;
    await tpost(retainBody(19, [UA, CA], []));
    swept = await tm.sweep();
    check("RC1", "the sweep stops an unleased User agent's sandbox idle past 30 minutes, on an install with no other traffic (RC1c)", same(swept, [UA]) && same(runningIds(), [CA]), `${JSON.stringify(swept)} running ${runningIds()}`);
    check("RC1", "a configured agent's sandbox (idle never by default) isn't stopped", runningIds().includes(CA));
    await tpost({ action: "remove", id: CA });

    // RC1b: a leased sandbox with no ensure for longer than the idle time survives.
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 20 }));
    const reportsIdle = await tpost(retainBody(20, [UA], [UA]));
    clock += 40 * MIN;
    const reportsNone = await tpost(retainBody(21, [UA], [UA]));
    // The manager's own removals reach the gateway on the next retain's answer, once (plan v2.2 2.22).
    check("RC1", "the next retain's answer reports the idle stop the manager decided (decided: UA, idle), and the one after reports nothing", same(reportsIdle.json?.decided, [{ id: UA, reason: "idle" }]) && same(reportsNone.json?.decided, []), `${JSON.stringify(reportsIdle.json)} then ${JSON.stringify(reportsNone.json)}`);
    swept = await tm.sweep();
    check("RC1b", "a sandbox leased by retain, with no ensure for longer than the idle time, survives the sweep", swept.length === 0 && same(runningIds(), [UA]), JSON.stringify(swept));

    // RC1d: leased for 40 minutes, then released: stopped only 30 minutes after the release.
    clock += 1 * MIN;
    await tpost(retainBody(22, [UA], []));
    clock += 20 * MIN;
    await tpost(retainBody(23, [UA], []));
    swept = await tm.sweep();
    const at20 = swept.length;
    clock += 11 * MIN;
    await tpost(retainBody(24, [UA], []));
    swept = await tm.sweep();
    check("RC1d", "a sandbox leased for 40 minutes, then released, is kept 20 minutes after the release and stopped 31 minutes after", at20 === 0 && same(swept, [UA]) && runningIds().length === 0, `${at20} then ${JSON.stringify(swept)}`);

    // RC5: a sandbox on another image is removed by the sweep once unleased.
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 25 }));
    clock += 4 * MIN;
    await tpost(retainBody(25, [UA], []));
    const pinned = T.knobs.imageId;
    T.knobs.imageId = `sha256:${"d".repeat(64)}`;
    swept = await tm.sweep();
    T.knobs.imageId = pinned;
    check("RC5", "the sweep removes an unleased sandbox made from another image than the guard's pinned one", same(swept, [UA]) && runningIds().length === 0, JSON.stringify(swept));

    // The sweep removes a network left with no container; a network being created isn't one.
    T.add(UA2, { labels: current, network: true });
    for (const c of [...T.containers.values()]) if (c.labels["com.mindstone.sandbox.id"] === UA2) T.containers.delete(c.engineId);
    await tpost(retainBody(26, [UA2], []));
    swept = await tm.sweep();
    check("RC2", "the sweep removes a sandbox network left with no container", same(swept, [UA2]) && ![...T.networks.values()].some((n) => n.labels["com.mindstone.sandbox.id"] === UA2), JSON.stringify(swept));

    // SW1, RC2: the sweep the manager scheduled (every 10 minutes) removes a stopped sandbox that isn't leased.
    T.add(UA3, { labels: current, state: "exited" });
    await tpost(retainBody(30, [UA3], []));
    T.reset();
    check("SW1", "the manager schedules its sweep every 10 minutes", typeof scheduled.fn === "function" && scheduled.ms === 10 * MIN, `${scheduled.ms}`);
    if (typeof scheduled.fn === "function") scheduled.fn();
    for (let i = 0; i < 40 && T.named("remove").length === 0; i += 1) await sleep(50);
    check("RC2", "the sweep the manager scheduled removes a stopped sandbox (after an engine restart, say) that isn't leased", T.named("remove").length === 1 && ![...T.containers.values()].some((c) => c.labels["com.mindstone.sandbox.id"] === UA3), `${T.named("remove").length} removals`);
    const sweepA = tm.sweep();
    const sweepB = tm.sweep();
    await sweepA;
    check("SW1", "a sweep asked for while one runs gets that one's answer (two sweeps never overlap)", sweepA === sweepB);

    // RC2: a removal the sweep decided from a list read before an ensure waiting in the id's queue made the sandbox is
    // checked again against the guard's list in the queue, and kept. The ensure's mark has run out by then, so only
    // the list read again can keep it.
    T.add(UA2, { labels: current });
    for (const c of [...T.containers.values()]) if (c.labels["com.mindstone.sandbox.id"] === UA2) T.containers.delete(c.engineId);
    await tpost(retainBody(31, [UA2], []));
    let openQueue;
    const held = new Promise((resolveQueue) => { openQueue = resolveQueue; });
    tm.inQueue(UA2, () => held);
    const waitingEnsure = tpost(ensureBody(UA2, { maxRunning: 2, generation: 31 }));
    await sleep(150);
    const decidedSweep = tm.sweep();
    await sleep(150);
    clock += 4 * MIN;
    openQueue();
    const [madeAgain, sweptAfter] = await Promise.all([waitingEnsure, decidedSweep]);
    check("RC2", "a removal the sweep decided (no container) before a waiting ensure made the sandbox lists again in the queue and keeps it", madeAgain.json?.started === true && same(sweptAfter, []) && runningIds().includes(UA2), `${JSON.stringify(madeAgain.json)} swept ${JSON.stringify(sweptAfter)} running ${runningIds()}`);

    // MG10: the sweep adds map entries only from a list read after the map last changed, so an entry removed while
    // its list was read stays removed. The guard's list is made, then held 300 ms, while UA2 is removed.
    const addressOf2 = Object.entries(timed.map()).find(([, owner]) => owner === UA2)?.[0];
    // MG10: the sweep maps again a running sandbox the map lacks (after a map write that failed, say).
    await tm.clearMap();
    await tm.sweep();
    check("MG10", "the sweep maps again a running sandbox the network map lacks", addressOf2 !== undefined && timed.map()[addressOf2] === UA2, JSON.stringify(timed.map()));
    T.knobs.delayAfter.set("list", 300);
    const slowSweep = tm.sweep();
    await sleep(100);
    T.knobs.delayAfter.delete("list");
    r = await tpost({ action: "remove", id: UA2 });
    await slowSweep;
    check("MG10", "the sweep doesn't put back a map entry removed while its list was read", addressOf2 !== undefined && r.json?.removed === true && !Object.values(timed.map()).includes(UA2) && !tm.networkMap.has(addressOf2), `${addressOf2} ${JSON.stringify(r.json)} ${JSON.stringify(timed.map())}`);
    // MG10: nor the entry of a sandbox whose removal is under way when the sweep reads its list (the map entry is
    // already gone, and the guard's remove is slow, so the list still shows the sandbox).
    await tpost(ensureBody(UA2, { maxRunning: 2, generation: 31 }));
    const addressNow = Object.entries(timed.map()).find(([, owner]) => owner === UA2)?.[0];
    T.knobs.delay.set("remove", 300);
    const removing2 = tpost({ action: "remove", id: UA2 });
    await sleep(100);
    await tm.sweep();
    T.knobs.delay.delete("remove");
    await removing2;
    check("MG10", "the sweep doesn't map again a sandbox whose removal was under way when its list was read", addressNow !== undefined && !Object.values(timed.map()).includes(UA2), `${addressNow} ${JSON.stringify(timed.map())}`);

    // RC1: with no retain for 6 minutes the gateway counts as gone: the leases its last retain gave end, and idle
    // stop counts from that moment. UA is leased for 40 minutes, then the gateway goes quiet.
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 40 }));
    clock += 4 * MIN;
    await tpost(retainBody(40, [UA], [UA]));
    check("RC1", "a retain's leased list leases its ids", tm.leased(UA));
    clock += 40 * MIN;
    await tpost(retainBody(41, [UA], [UA]));
    clock += 11 * MIN;
    check("RC1", "with no retain for 6 minutes the gateway counts as gone: its leases end", !tm.leased(UA));
    swept = await tm.sweep();
    const quietAt5 = swept.length;
    clock += 26 * MIN;
    swept = await tm.sweep();
    check("RC1", "a sandbox leased until the gateway went quiet is kept for its idle time from then (kept 5 minutes after, stopped 31 minutes after)", quietAt5 === 0 && same(swept, [UA]) && runningIds().length === 0, `${quietAt5} then ${JSON.stringify(swept)}`);

    // RC1: an ensure's own mark still leases while the gateway counts as gone (the ensure came from a gateway that is
    // there): at a cap of one, the sandbox ensured a moment ago isn't evicted.
    await tpost(ensureBody(UA, { maxRunning: 2, generation: 42 }));
    T.reset();
    r = await tpost(ensureBody(UA2, { maxRunning: 1, generation: 42 }));
    check("RC1", "with the gateway gone, a sandbox ensured a moment ago is still leased: an ensure at the cap answers all_busy and evicts nothing", r.status === 409 && r.json?.error === "all_busy" && T.named("remove").length === 0 && same(runningIds(), [UA]), `${JSON.stringify(r.json)} running ${runningIds()}`);
    await tpost({ action: "remove", id: UA });
  }

  // --- The network map is rebuilt from the guard's list when the manager starts. ---
  {
    const mapAfter = rebuilt.map();
    const net = [...rebuilt.stub.networks.values()][0];
    check("MG10", "a manager that starts rebuilds the network map from the guard's list", mapAfter[net.egressAddress] === UA && Object.keys(mapAfter).length === 1, JSON.stringify(mapAfter));
  }

  // --- An answer outside the guard's schema is refused, whatever it says. ---
  stub.reset();
  stub.knobs.bend.set("list", (answer) => ({ ...answer, containers: answer.containers.map((c) => ({ ...c, privileged: true })) }));
  stub.add(UA2, { state: "exited" });
  r = await post(ensureBody(UA));
  stub.knobs.bend.delete("list");
  check("MGS", "a guard answer outside the guard's schema is refused (502 guard_error), and nothing is made", r.status === 502 && r.json?.error === "guard_error" && /schema/.test(r.json?.detail ?? "") && stub.named("createNetwork").length === 0, JSON.stringify(r.json));
  for (const c of [...stub.containers.values()]) if (c.labels["com.mindstone.sandbox.id"] === UA2) stub.containers.delete(c.engineId);
  for (const n of [...stub.networks.values()]) if (n.labels["com.mindstone.sandbox.id"] === UA2) stub.networks.delete(n.engineId);

  // --- Every call the manager sent, and every answer the stub gave, was of the guard's schema. ---
  const invalid = [main, noProject, small, paced, timed, rebuilt].reduce((n, m) => n + m.stub.invalidCalls + m.stub.invalidAnswers, 0);
  check("MG1", "every call the manager sent was in the guard's schema, and every answer too", invalid === 0, `${invalid} outside it`);

  // --- The audit: one line per request, never a token, a hash or a credential. ---
  const secrets = [MANAGER_TOKEN, TOKEN, TOKEN2, CRED];
  const leaks = [...audit, ...decisions].filter((line) => secrets.some((s) => line.includes(s)));
  const shaped = audit.every((line) => { try { const j = JSON.parse(line); return typeof j.manager === "string" && "id" in j && typeof j.outcome === "string" && Number.isInteger(j.ms); } catch { return false; } });
  check("MG1", "one audit line per request (action, id, outcome, ms)", audit.length > 50 && shaped, `${audit.length} lines`);
  check("MG1", "no audit line holds a token, a token hash or a credential", leaks.length === 0, leaks[0]);
  check("MG1", "the manager logs each removal it decides, with its reason (and no secret)", decisions.some((l) => l.includes('"manager":"evicted"')) && decisions.some((l) => l.includes('"manager":"idle"')) && decisions.some((l) => l.includes('"manager":"retain"')), `${decisions.length} lines`);

  // --- G3: the manager runs only the manager. Its modules start no program and load no code at run time. ---
  const forbidden = /["'](node:)?(child_process|worker_threads|vm|cluster|net|dgram|inspector|repl|module)["']|\beval\s*\(|\bnew\s+Function\b|\bFunction\s*\(|process\.(binding|dlopen|getBuiltinModule)|\bimport\s*\(|\brequire\s*\(/;
  for (const file of ["sandbox/control/manager.mjs", "sandbox/control/guard.mjs", "sandbox/control/contract.mjs"]) {
    const text = readFileSync(join(ROOT, file), "utf8").replace(/^\s*\/\/.*$/gm, "");
    const hit = forbidden.exec(text);
    check("G3", `${file} (loaded by the manager) starts no program and loads no code at run time`, !hit, hit?.[0]);
  }
  const imports = [...readFileSync(join(ROOT, "sandbox/control/manager.mjs"), "utf8").matchAll(/^import .* from "([^"]+)";$/gm)].map((m) => m[1]).sort().join(",");
  check("G3", "the manager imports only node:http, node:crypto, node:fs/promises, node:path, node:url, the contract and the guard's helpers", imports === "./contract.mjs,./guard.mjs,node:crypto,node:fs/promises,node:http,node:path,node:url", imports);

  // --- G8's image half: the manager's image runs it as a non-root user, with no shell in between. ---
  const dockerfile = readFileSync(join(ROOT, "sandbox/control/Dockerfile.manager"), "utf8").replace(/^\s*#.*$/gm, "");
  const user = /^USER\s+(\S+)\s*$/m.exec(dockerfile)?.[1] ?? "";
  const [uid, gid] = user.split(":");
  check("G8", "the manager's image runs as a numeric non-root uid and gid, not the sandbox's 1000", /^[1-9][0-9]*$/.test(uid ?? "") && /^[1-9][0-9]*$/.test(gid ?? "") && uid !== "1000", user);
  check("G8", "its entrypoint is node on the manager, in exec form (no shell), with no CMD", /^ENTRYPOINT \["node", "--disallow-code-generation-from-strings", "\/app\/control\/manager\.mjs"\]\s*$/m.test(dockerfile) && !/^CMD\b/m.test(dockerfile), (dockerfile.match(/^(ENTRYPOINT|CMD).*$/gm) ?? []).join(" | "));
  const copies = (dockerfile.match(/^COPY .*$/gm) ?? []).join(" | ");
  check("G8", "it copies only the manager, the guard's helpers, the contract and its schemas", /^COPY sandbox\/control\/manager\.mjs sandbox\/control\/guard\.mjs sandbox\/control\/contract\.mjs sandbox\/control\/guard-rpc\.schema\.json sandbox\/control\/engine-requests\.schema\.json \/app\/control\/\s*$/.test(copies), copies);
  // Its one RUN only makes the stack's volume roots (S5a): every command in it is `install -d`, so nothing is installed.
  // Docker reads instructions in any case and after leading space, so the RUN and ADD matches are case-insensitive and
  // allow leading space (a `run apt-get` is a RUN); ADD (a URL or an archive it unpacks) is not allowed at all.
  const joined = dockerfile.replace(/\\[ \t]*\r?\n/g, " ");
  const runs = joined.match(/^[ \t]*RUN\b.*$/gim) ?? [];
  const adds = joined.match(/^[ \t]*ADD\b.*$/gim) ?? [];
  const onlyFolders = runs.every((line) => line.replace(/^[ \t]*RUN\s+/i, "").split("&&").every((command) => /^\s*install -d( -[ogm] \S+)* \/run\/mindstone-[a-z-]+\s*$/.test(command)));
  check("G8", "it installs nothing and exposes no engine socket (its only RUN makes the stack's volume roots with install -d; no ADD)", runs.length <= 1 && onlyFolders && adds.length === 0 && !/docker\.sock/.test(dockerfile), [...runs, ...adds].join(" | "));
} catch (error) {
  fail("MG", "the smoke stopped on an error", error.stack);
} finally {
  for (const server of servers) server.close();
  for (const m of [main, noProject, small, paced, timed, rebuilt]) await m.stub.close();
  rmSync(WORK, { recursive: true, force: true });
}

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the sandbox manager takes only its one request, asks the guard only what it should, and keeps one sandbox per id current (#396)");
