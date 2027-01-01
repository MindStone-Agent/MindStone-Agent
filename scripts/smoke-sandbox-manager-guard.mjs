// The sandbox manager against the real engine guard (#396, S2b's integration run): sandbox/control/manager.mjs asks
// sandbox/control/guard.mjs over the guard's own Unix socket (mode 0660 in a second group of the runner's), and the
// guard drives the stub engine (scripts/stub-docker-engine.mjs), which answers as Docker does where the guard depends on
// it. Rows IG1 to IG13: create, keep and recreate (a new token hash, new limits); the project agent; a stopped
// container removed and created again; the network map from the guard's real answers; stop; retain and another
// install's objects (RC4); eviction at the cap; the guard's own network ceiling (CAP5); a failed create rolled
// back; two ensures for one id at once. No Docker, no network but loopback. The manager's own rules are mutated against
// scripts/smoke-sandbox-manager.mjs (the stub guard); this run shows the two halves agree.
// Run by scripts/smoke-sandbox-manager-guard.sh (npm run smoke:sandbox-manager-guard). Ports: MINDSTONE_SMOKE_PORT_BASE
// + 88 and + 89.
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { configuredAgentSandboxId } from "../sandbox/control/contract.mjs";
import { canonicalLimits, createGuard, loadGuardConfig, serveGuard } from "../sandbox/control/guard.mjs";
import { createManager, loadManagerConfig, serveManager } from "../sandbox/control/manager.mjs";
import { startStubEngine } from "./stub-docker-engine.mjs";

process.umask(0o077);
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-manager-guard-"));
const SOCKET_GID = process.getuid() === 0 ? 4242 : process.getgroups().find((g) => g !== process.getgid() && g !== statSync(WORK).gid && g !== 0);
if (SOCKET_GID === undefined) { console.log("FAIL IG the runner is in no second group to give the guard's socket"); process.exit(1); }
const BASE = Number(process.env.MINDSTONE_SMOKE_PORT_BASE || 45800);
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, detail));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

const INSTALL = "0123456789abcdef0123456789abcdef";
const OTHER_INSTALL = "fedcba9876543210fedcba9876543210";
const TOKEN = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
const TOKEN2 = "2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae";
const CRED = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const UA = "ua-k3x9q2m8p1z7";
const UA2 = "ua-m2n4b6v8c0x1";
const PA = configuredAgentSandboxId("default");
const UA_LIMITS = { memoryMb: 2048, cpus: 1, pids: 256, workspaceMb: 1024, commandTimeoutSeconds: 300 };
const PA_LIMITS = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 64, commandTimeoutSeconds: 1800 };
const MIN = 60_000;
const ensureBody = (id, over = {}) => ({ action: "ensure", id, limits: { ...UA_LIMITS }, tokenSha256: TOKEN, egressCredential: CRED, project: false, maxRunning: 8, generation: 1, ...over });
const retainBody = (generation, ids, leased = []) => ({ action: "retain", generation, ids, leased, idle: { configured: 0, users: 30 } });
const MANAGER_TOKEN = "m".repeat(64);
writeFileSync(join(WORK, "manager-token"), `${MANAGER_TOKEN}\n`);

let sockets = 0;
const servers = [];
const engines = [];
async function stack({ guardEnv = {}, managerEnv = {}, port }) {
  const engineSocket = join(WORK, `engine${(sockets += 1)}.sock`);
  const engine = await startStubEngine(engineSocket, {});
  engines.push(engine);
  engine.addContainer("mindstone-gateway-1", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "False" });
  engine.addContainer("mindstone-egress-1", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "egress", "com.docker.compose.oneoff": "False" });
  const { config: guardConfig, problems } = loadGuardConfig({
    MINDSTONE_INSTALL_ID: INSTALL, MINDSTONE_COMPOSE_PROJECT: "mindstone", MINDSTONE_SANDBOX_IMAGE: "mindstone-agent-sandbox:latest",
    MINDSTONE_DOCKER_SOCKET_PATH: engineSocket, MINDSTONE_SANDBOX_MEMORY: "2g", MINDSTONE_SANDBOX_CPUS: "2", MINDSTONE_SANDBOX_PIDS: "512",
    MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g", MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g", MINDSTONE_GUARD_SOCKET_GID: String(SOCKET_GID),
    MINDSTONE_PROJECT_DIR: "/home/dev/game", MINDSTONE_PROJECT_ID: "native-linux:2049:131074", MINDSTONE_PROJECT_AGENT: "default",
    MINDSTONE_SANDBOX_UID: "1001", MINDSTONE_SANDBOX_GID: "1001", ...guardEnv,
  });
  if (problems.length > 0) throw new Error(`guard config: ${problems.join(", ")}`);
  const guard = createGuard({ config: guardConfig, log: () => {} });
  await guard.start();
  const guardSocket = join(WORK, `guard${sockets}.sock`);
  servers.push(await serveGuard(guard, guardSocket, guardConfig.socketGid));
  const mapFile = join(WORK, `networks${sockets}.json`);
  const { config } = loadManagerConfig({
    MINDSTONE_MANAGER_PORT: String(port), MINDSTONE_MANAGER_HOST: "127.0.0.1", MINDSTONE_MANAGER_TOKEN_FILE: join(WORK, "manager-token"),
    MINDSTONE_GUARD_SOCKET: guardSocket, MINDSTONE_EGRESS_NETWORK_MAP: mapFile, MINDSTONE_SANDBOX_MEMORY: "2g", MINDSTONE_SANDBOX_CPUS: "2",
    MINDSTONE_SANDBOX_PIDS: "512", MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g", MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g", MINDSTONE_SANDBOX_MAX_RUNNING: "2",
    MINDSTONE_PROJECT_AGENT: "default", ...managerEnv,
  });
  const clock = { t: 3_000_000_000_000 };
  const manager = createManager({ config, now: () => clock.t, log: () => {} });
  await manager.start();
  servers.push(await serveManager(manager, config, { log: () => {} }));
  const post = async (body) => {
    const response = await fetch(`http://127.0.0.1:${port}/v1/sandbox`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${MANAGER_TOKEN}` }, body: JSON.stringify(body) });
    return { status: response.status, json: await response.json().catch(() => undefined) };
  };
  const byName = (id) => [...engine.containers.values()].find((c) => c.name === `mindstone-sbx-${id}`);
  const runningIds = () => [...engine.containers.values()].filter((c) => c.State === "running" && c.name.startsWith("mindstone-sbx-")).map((c) => c.name.replace("mindstone-sbx-", "")).sort();
  const map = () => JSON.parse(readFileSync(mapFile, "utf8"));
  return { engine, guard, manager, post, clock, byName, runningIds, map };
}

try {
  const s = await stack({ port: BASE + 88 });
  let r = await s.post(ensureBody(UA));
  const first = s.byName(UA);
  check("IG1", "ensure through the real guard creates and starts the sandbox", r.status === 200 && r.json?.started === true && first?.State === "running", JSON.stringify(r.json));
  check("IG1", "the network map holds egress's address on the sandbox's network, from the guard's real answer", r.json?.egress === true && Object.values(s.map()).includes(UA), JSON.stringify(s.map()));
  r = await s.post(ensureBody(UA));
  check("IG2", "the same token hash, image, limits and project folder: kept (the manager reads the guard's labels as the guard writes them)", r.json?.started === false && s.byName(UA)?.Id === first.Id, JSON.stringify(r.json));
  r = await s.post(ensureBody(UA, { tokenSha256: TOKEN2 }));
  check("IG3", "a new token hash: removed and created again through the guard", r.json?.started === true && s.byName(UA)?.Id !== first.Id && s.byName(UA)?.State === "running", JSON.stringify(r.json));
  r = await s.post(ensureBody(PA, { project: true, limits: { ...PA_LIMITS } }));
  const pa = s.byName(PA);
  check("IG4", "the project agent's sandbox is made with the project folder the guard approves, and labeled with it", r.json?.started === true && pa?.Labels?.["com.mindstone.sandbox.project"] === "native-linux:2049:131074", JSON.stringify(r.json));
  r = await s.post(ensureBody(PA, { project: true, limits: { ...PA_LIMITS } }));
  check("IG4", "the project agent ensured again: kept (the label matches the guard's approval)", r.json?.started === false && s.byName(PA)?.Id === pa.Id, JSON.stringify(r.json));
  // A stopped container: the manager removes it and creates it anew (it never asks the guard to start it again).
  s.byName(UA).State = "exited";
  const exitedId = s.byName(UA).Id;
  r = await s.post(ensureBody(UA, { tokenSha256: TOKEN2 }));
  check("IG5", "a stopped container is created anew, never restarted", r.json?.started === true && s.byName(UA)?.Id !== exitedId && s.byName(UA)?.State === "running", JSON.stringify(r.json));
  // RC4: another install's sandbox is never touched.
  const otherId = s.engine.addContainer("other-sbx-ua-other", { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": "ua-other" });
  s.clock.t += 7 * MIN;
  r = await s.post(retainBody(10, [PA], []));
  check("IG6", "retain removes this install's sandboxes it doesn't keep, through the guard", r.status === 200 && same(r.json?.removed, [UA]) && same(s.runningIds(), [PA]), JSON.stringify(r.json));
  check("RC4", "another install's sandbox survives the retain", s.engine.containers.has(otherId));
  await s.manager.sweep();
  check("RC4", "another install's sandbox survives the sweep", s.engine.containers.has(otherId));
  check("IG6", "the removed sandbox's map entry is gone", !Object.values(s.map()).includes(UA), JSON.stringify(s.map()));
  // Eviction at the cap (2), through the real guard.
  r = await s.post(ensureBody(UA, { generation: 11 }));
  s.clock.t += 4 * MIN;
  await s.post(retainBody(11, [PA, UA], [PA]));
  r = await s.post(ensureBody(UA2, { generation: 11 }));
  check("IG7", "at the cap, the unleased sandbox is removed through the guard and the new one starts", r.json?.started === true && same(s.runningIds(), [PA, UA2].sort()), `${JSON.stringify(r.json)} running ${s.runningIds()}`);
  r = await s.post({ action: "stop", id: UA2 });
  check("IG8", "stop removes the sandbox and its map entry through the guard", r.json?.stopped === true && s.byName(UA2) === undefined && !Object.values(s.map()).includes(UA2), JSON.stringify(r.json));
  // IG11 (MG9's first half through the real guard): a container outside this install's labels holds the sandbox's
  // name, so the engine refuses the create, and the network the request made is removed. The other container is left
  // because the guard never lists or removes an object without this install's labels; MG9's second half (an object for
  // the id that the request didn't make) is in scripts/smoke-sandbox-manager.mjs.
  const squatter = s.engine.addContainer(`mindstone-sbx-${UA2}`, {});
  r = await s.post(ensureBody(UA2, { generation: 12 }));
  const networkLeft = [...s.engine.networks.values()].some((n) => n.Labels?.["com.mindstone.sandbox.id"] === UA2);
  check("IG11", "a failed create through the real guard is rolled back: the network it made is removed, nothing is mapped, and the other install's container is left", r.status >= 400 && r.json?.ok !== true && !networkLeft && s.engine.containers.has(squatter) && !Object.values(s.map()).includes(UA2), `${r.status} ${JSON.stringify(r.json)} network left ${networkLeft}`);
  s.engine.containers.delete(squatter);
  // IG12 (MG11 through the real guard): two ensures for one id at once make one container, and both are answered.
  const [both1, both2] = await Promise.all([s.post(ensureBody(UA2, { generation: 12 })), s.post(ensureBody(UA2, { generation: 12 }))]);
  const madeFor2 = [...s.engine.containers.values()].filter((c) => c.name === `mindstone-sbx-${UA2}`);
  check("IG12", "two ensures for one id at once through the real guard: one container made, both answered ok", both1.json?.ok === true && both2.json?.ok === true && [both1.json.started, both2.json.started].filter(Boolean).length === 1 && madeFor2.length === 1, `${JSON.stringify(both1.json)} ${JSON.stringify(both2.json)} ${madeFor2.length} made`);
  // IG13 (MG7 through the real guard): new limits remove the sandbox and create it again with them.
  const beforeLimits = s.byName(UA2)?.Id;
  const newLimits = { ...UA_LIMITS, cpus: 2 };
  r = await s.post(ensureBody(UA2, { generation: 12, limits: newLimits }));
  check("IG13", "new limits through the real guard: removed and created again, labeled with the new limits", r.json?.started === true && s.byName(UA2)?.Id !== beforeLimits && s.byName(UA2)?.Labels?.["com.mindstone.sandbox.limits"] === canonicalLimits(newLimits), `${JSON.stringify(r.json)} ${s.byName(UA2)?.Labels?.["com.mindstone.sandbox.limits"]}`);
  // The manager started after the guard had a running sandbox: the map is rebuilt from the guard's list.
  const { config: restartConfig } = loadManagerConfig({ MINDSTONE_GUARD_SOCKET: join(WORK, "guard1.sock"), MINDSTONE_EGRESS_NETWORK_MAP: join(WORK, "networks-restart.json"), MINDSTONE_MANAGER_TOKEN_FILE: join(WORK, "manager-token") });
  const restarted = createManager({ config: restartConfig, log: () => {} });
  await restarted.start();
  const rebuiltMap = JSON.parse(readFileSync(join(WORK, "networks-restart.json"), "utf8"));
  check("IG9", "a manager that starts rebuilds the network map from the real guard's list", Object.values(rebuiltMap).includes(PA), JSON.stringify(rebuiltMap));

  // The guard's own network ceiling (1) while the manager's is higher: all_busy.
  const tight = await stack({ port: BASE + 89, guardEnv: { MINDSTONE_SANDBOX_MAX_RUNNING: "1" }, managerEnv: { MINDSTONE_SANDBOX_MAX_RUNNING: "16" } });
  await tight.post(ensureBody(UA));
  r = await tight.post(ensureBody(UA2));
  check("IG10", "CAP5: the guard's own network ceiling refuses a second network, answered all_busy (409)", r.status === 409 && r.json?.error === "all_busy" && tight.byName(UA2) === undefined, JSON.stringify(r.json));
} catch (error) {
  fail("IG", "the smoke stopped on an error", error.stack);
} finally {
  for (const server of servers) server.close();
  for (const engine of engines) await engine.close();
  rmSync(WORK, { recursive: true, force: true });
}

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the sandbox manager drives the real engine guard: create, keep, recreate, retain, evict and stop, only this install's (#396)");
process.exit(0);
