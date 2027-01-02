// The engine guard (#396): rows GU1 to GU21 against a stub engine on a Unix socket (scripts/stub-docker-engine.mjs).
// The guard's own server takes every call, as the sandbox manager will send it. No Docker, no network.
// Run by scripts/smoke-sandbox-guard.sh (npm run smoke:sandbox-guard).
import { request } from "node:http";
import fs, { mkdtempSync, readFileSync, readdirSync, rmSync, statSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { configuredAgentSandboxId, validateEngineRequest } from "../sandbox/control/contract.mjs";
import {
  API, assertNetworkBody, assertSandboxBody, assertSandboxInvariants, assertSpec, buildContainerBody, buildNetworkBody, createEngineCall,
  createGuard, loadGuardConfig, serveGuard,
} from "../sandbox/control/guard.mjs";
import { startStubEngine } from "./stub-docker-engine.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
// A fixed umask, so the private-until-grouped row sees the guard's own umask at work.
process.umask(0o077);
const WORK = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-guard-"));
// A group the runner is in that a new file doesn't get anyway, so the socket row sees the guard's own chown.
const SOCKET_GID = process.getuid() === 0 ? 4242 : process.getgroups().find((g) => g !== process.getgid() && g !== statSync(WORK).gid && g !== 0);
if (SOCKET_GID === undefined) { console.log("FAIL GU1 the runner is in no second group to give the guard's socket"); process.exit(1); }
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const check = (row, what, cond, detail) => (cond ? ok(row, what) : fail(row, what, detail));
const clone = (v) => structuredClone(v);
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

const INSTALL = "0123456789abcdef0123456789abcdef";
const OTHER_INSTALL = "fedcba9876543210fedcba9876543210";
const IMAGE_ID = `sha256:${"a".repeat(64)}`;
const TOKEN = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
const CRED = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const UA = "ua-k3x9q2m8p1z7";
const CA = configuredAgentSandboxId("helper");
const PA = configuredAgentSandboxId("default");
const UA_LIMITS = { memoryMb: 2048, cpus: 1, pids: 256, workspaceMb: 1024, commandTimeoutSeconds: 300 };
const CA_LIMITS = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 1024, commandTimeoutSeconds: 1800 };
const PA_LIMITS = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 64, commandTimeoutSeconds: 1800 };
const spec = (limits, project = false) => ({ limits: clone(limits), tokenSha256: TOKEN, egressCredential: CRED, project });

let sockets = 0;
const sock = (name) => join(WORK, `${name}${(sockets += 1)}.sock`);
const baseEnv = (engine) => ({
  MINDSTONE_INSTALL_ID: INSTALL,
  MINDSTONE_COMPOSE_PROJECT: "mindstone",
  MINDSTONE_SANDBOX_IMAGE: "mindstone-agent-sandbox:latest",
  MINDSTONE_DOCKER_SOCKET_PATH: engine,
  MINDSTONE_SANDBOX_MEMORY: "2g",
  MINDSTONE_SANDBOX_CPUS: "2",
  MINDSTONE_SANDBOX_PIDS: "512",
  MINDSTONE_SANDBOX_WORKSPACE_SIZE: "1g",
  MINDSTONE_SANDBOX_SCRATCH_SIZE: "1g",
  // A second group of the runner's stands in for the one the guard and the manager share.
  MINDSTONE_GUARD_SOCKET_GID: String(SOCKET_GID),
});
const PROJECT_ENV = {
  MINDSTONE_PROJECT_DIR: "/home/dev/game",
  MINDSTONE_PROJECT_ID: "native-linux:2049:131074",
  MINDSTONE_PROJECT_AGENT: "default",
  MINDSTONE_SANDBOX_UID: "1001",
  MINDSTONE_SANDBOX_GID: "1001",
};

async function setup({ env = {}, stub: stubOptions = {}, stack = true, now } = {}) {
  const engineSocket = sock("engine");
  const stub = await startStubEngine(engineSocket, stubOptions);
  const ids = {};
  // The stack's gateway and egress as compose makes them: a service container carries com.docker.compose.oneoff=False
  // (a `docker compose run` one-off carries True), and the guard's R5 lookup takes only the service's.
  if (stack) {
    ids.gateway = stub.addContainer("mindstone-gateway-1", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "False" });
    ids.egress = stub.addContainer("mindstone-egress-1", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "egress", "com.docker.compose.oneoff": "False" });
  }
  const { config, problems } = loadGuardConfig({ ...baseEnv(engineSocket), ...env });
  const lines = [];
  const guard = createGuard({ config, log: (line) => lines.push(line), ...(now ? { now } : {}) });
  if (problems.length === 0) await guard.start();
  else guard.state.reason = problems.join(", ");
  const guardSocket = sock("guard");
  const server = await serveGuard(guard, guardSocket, config.socketGid);
  const call = (body, { method = "POST", path = "/v1/call", type = "application/json", raw } = {}) => new Promise((resolve, reject) => {
    const bytes = Buffer.from(raw ?? JSON.stringify(body), "utf8");
    const req = request({ socketPath: guardSocket, method, path, headers: { "content-type": type, "content-length": bytes.length } }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => { try { resolve({ status: res.statusCode, answer: JSON.parse(Buffer.concat(chunks).toString("utf8")) }); } catch (e) { reject(e); } });
    });
    req.on("error", reject);
    req.end(bytes);
  });
  const close = async () => { await new Promise((r) => server.close(r)); await stub.close(); };
  return { stub, guard, config, call, close, ids, lines, guardSocket };
}
const mutating = (stub, from = 0) => stub.requests.slice(from).filter((r) => r.method !== "GET").map((r) => `${r.method} ${r.path.replace(/[0-9a-f]{64}/g, "<id>")}`);
async function makeSandbox(env, id, s) {
  await env.call({ call: "createNetwork", id });
  await env.call({ call: "connect", id });
  const created = await env.call({ call: "createContainer", id, spec: s });
  await env.call({ call: "start", id });
  return created;
}

// --- Fixtures: the create bodies, written here independently of the guard's template code. ---
const name = (id) => `mindstone-sbx-${id}`;
const envList = (dflt, max, id) => [`SANDBOX_TOKEN_SHA256=${TOKEN}`, `SANDBOX_DEFAULT_TIMEOUT_SECONDS=${dflt}`, `SANDBOX_MAX_TIMEOUT_SECONDS=${max}`, "MINDSTONE_SANDBOX_EGRESS_PROXY=http://egress:3128", `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${CRED}`, `MINDSTONE_SANDBOX_ID=${id}`];
const labels = (id, limits, project = "none") => ({ "com.mindstone.sandbox": "1", "com.mindstone.install": INSTALL, "com.mindstone.sandbox.id": id, "com.mindstone.sandbox.token": TOKEN, "com.mindstone.sandbox.image": IMAGE_ID, "com.mindstone.sandbox.limits": `{"memoryMb":${limits.memoryMb},"cpus":${limits.cpus},"pids":${limits.pids},"workspaceMb":${limits.workspaceMb},"commandTimeoutSeconds":${limits.commandTimeoutSeconds}}`, "com.mindstone.sandbox.project": project });
const hostBase = (id, mem, cpus, pids) => ({ Init: true, ReadonlyRootfs: true, Privileged: false, CapDrop: ["ALL"], SecurityOpt: ["no-new-privileges:true"], IpcMode: "private", CgroupnsMode: "private", RestartPolicy: { Name: "no" }, NetworkMode: name(id), Memory: mem * 1048576, MemorySwap: mem * 1048576, NanoCpus: cpus * 1e9, PidsLimit: pids });
const SKILLS = { Type: "volume", Source: "mindstone_skill-files", Target: "/skills", ReadOnly: true };
const FIXTURE = {
  [UA]: {
    Image: IMAGE_ID, User: "1000:1000", Hostname: "sandbox", Env: envList(300, 300, UA), Labels: labels(UA, UA_LIMITS),
    HostConfig: { ...hostBase(UA, 2048, 1, 256), Tmpfs: { "/workspace": "rw,exec,nosuid,nodev,size=1024m,uid=1000,gid=1000,mode=0755", "/tmp": "rw,noexec,nosuid,nodev,size=512m,mode=1777" } },
    NetworkingConfig: { EndpointsConfig: { [name(UA)]: { Aliases: [`sbx-${UA}`] } } },
  },
  [CA]: {
    Image: IMAGE_ID, User: "1000:1000", Hostname: "sandbox", Env: envList(300, 1800, CA), Labels: labels(CA, CA_LIMITS),
    HostConfig: { ...hostBase(CA, 2048, 2, 512), Tmpfs: { "/workspace": "rw,exec,nosuid,nodev,size=1024m,uid=1000,gid=1000,mode=0755", "/tmp": "rw,noexec,nosuid,nodev,size=512m,mode=1777" }, Mounts: [SKILLS] },
    NetworkingConfig: { EndpointsConfig: { [name(CA)]: { Aliases: [`sbx-${CA}`] } } },
  },
  [PA]: {
    Image: IMAGE_ID, User: "1001:1001", Hostname: "sandbox",
    Env: [...envList(300, 1800, PA), "SANDBOX_PROJECT_DIR=/workspace/project", "SANDBOX_SCRATCH_DIR=/scratch", "SANDBOX_PROJECT_HOST_DIR=/home/dev/game", "SANDBOX_PROJECT_EXPECT=native-linux:2049:131074"],
    Labels: labels(PA, PA_LIMITS, "native-linux:2049:131074"),
    HostConfig: {
      ...hostBase(PA, 2048, 2, 512),
      Tmpfs: { "/workspace": "rw,exec,nosuid,nodev,size=64m,uid=1001,gid=1001,mode=0755", "/tmp": "rw,noexec,nosuid,nodev,size=512m,mode=1777", "/scratch": "rw,exec,nosuid,nodev,size=1024m,uid=1001,gid=1001,mode=0700" },
      Mounts: [SKILLS,
        { Type: "bind", Source: "/home/dev/game", Target: "/workspace/project", ReadOnly: false, BindOptions: { CreateMountpoint: false } },
        { Type: "bind", Source: "/home/dev/game/.git", Target: "/workspace/project/.git", ReadOnly: true, BindOptions: { CreateMountpoint: false } }],
    },
    NetworkingConfig: { EndpointsConfig: { [name(PA)]: { Aliases: [`sbx-${PA}`] } } },
  },
};

try {
  // --- GU1: a refused call reaches the engine with zero bytes. ---
  {
    const env = await setup();
    const before = env.stub.raw;
    const beforeRequests = env.stub.requests.length;
    const refusedCalls = [
      ["an unknown call", { call: "exec", id: UA }],
      ["a call with an extra key", { call: "start", id: UA, image: "alpine" }],
      ["an id outside the rule", { call: "start", id: "ua-ABC" }],
      ["a spec with a mount", { call: "createContainer", id: UA, spec: { ...spec(UA_LIMITS), mounts: ["/:/host"] } }],
      ["a call that isn't an object", ["start", UA]],
    ];
    for (const [what, body] of refusedCalls) {
      const { answer } = await env.call(body);
      check("GU1", `${what} is refused`, answer.ok === false && answer.error === "invalid_call", JSON.stringify(answer));
    }
    // Each by its own status, so a check that fails open is seen even where the schema would refuse the call anyway.
    for (const [what, opts, want] of [["another path", { path: "/v1/exec" }, 404], ["another method", { method: "PUT" }, 405], ["not JSON", { raw: "{nope" }, 400], ["another content type", { type: "text/plain" }, 415], ["a body over 16 KB", { raw: JSON.stringify({ call: "state", pad: "x".repeat(17000) }) }, 413]]) {
      const { status, answer } = await env.call({ call: "state" }, opts);
      check("GU1", `${what} is refused (${want})`, status === want && answer.ok === false, `${status} ${JSON.stringify(answer)}`);
    }
    check("GU1", "every refused call reached the engine with zero bytes and no request", env.stub.raw === before && env.stub.requests.length === beforeRequests, `${env.stub.raw - before} bytes, ${env.stub.requests.length - beforeRequests} requests`);
    const info = statSync(env.guardSocket);
    check("GU1", "the guard's socket is 0660 in the group the guard and the manager share", (info.mode & 0o777) === 0o660 && info.gid === SOCKET_GID, `${(info.mode & 0o777).toString(8)} gid ${info.gid}`);
    // The socket's mode at the moment the guard gives it to the group: the guard's alone until then.
    const realChown = fs.lchownSync;
    let modeAtChown = -1;
    fs.lchownSync = (path, uid, gid) => { modeAtChown = fs.lstatSync(path).mode & 0o777; return realChown(path, uid, gid); };
    syncBuiltinESMExports();
    let privateServer;
    try { privateServer = await serveGuard(env.guard, sock("private"), String(SOCKET_GID)); }
    finally { fs.lchownSync = realChown; syncBuiltinESMExports(); }
    check("GU1", "the guard's socket is the guard's alone until it's given to the group", modeAtChown === 0o600, modeAtChown.toString(8));
    await new Promise((resolve) => privateServer.close(resolve));
    const { problems } = loadGuardConfig({ ...baseEnv("/dev/null"), MINDSTONE_GUARD_SOCKET_GID: "" });
    check("GU1", "the guard's config names a missing socket group", problems.includes("MINDSTONE_GUARD_SOCKET_GID"), problems.join(", "));
    for (const [what, value] of [["no group", ""], ["a hex group", "0x3e8"], ["a group with a space", " 1000"]]) {
      let refusedToServe = "";
      try { (await serveGuard(env.guard, sock("nogroup"), value)).close(); } catch (error) { refusedToServe = error.message; }
      check("GU1", `the guard won't serve with ${what}`, refusedToServe.includes("MINDSTONE_GUARD_SOCKET_GID"), refusedToServe || "served");
    }
    // No compose file puts the guard's socket volume in any service but the guard and the manager. YAML this reader
    // can't follow (anchors, aliases, merge keys, extends, volumes_from, a shared pid or ipc namespace, the engine's
    // volume folder) is refused outright, and so is a services line it can't read. The installers also check the
    // resolved config (compose.override.yml included), which this can't see.
    const composeDir = join(ROOT, "deploy/docker");
    const leaks = [];
    const unfollowable = /(^|[\s:[,-])[&*][A-Za-z0-9_-]+|<<\s*:|\b(?:volumes_from|extends)\s*:|\b(?:pid|ipc|network_mode)\s*:\s*["']?(?:service:|container:|host\b)|\/var\/lib\/docker/;
    for (const file of readdirSync(composeDir).filter((f) => /\.ya?ml$/.test(f))) {
      let top = "";
      let service = "";
      readFileSync(join(composeDir, file), "utf8").split("\n").forEach((raw, i) => {
        const at = `${file}:${i + 1}`;
        const line = raw.replace(/\s+#.*$/, "").replace(/^\s*#.*$/, "");
        if (line.trim() === "") return;
        const topKey = /^([A-Za-z_][\w-]*):(.*)$/.exec(line);
        if (topKey) { top = topKey[1]; service = ""; }
        if (unfollowable.test(line)) { leaks.push(`${at} (YAML the check can't follow)`); return; }
        if (topKey) {
          if (top === "services" && topKey[2].trim() !== "") leaks.push(`${at} (services isn't in block style)`);
          return;
        }
        if (top === "services" && /^ {0,3}\S/.test(line)) {
          const serviceKey = /^ {2}(["']?)([A-Za-z0-9_.-]+)\1:\s*$/.exec(line);
          if (serviceKey) service = serviceKey[2];
          else leaks.push(`${at} (a services line the check can't read)`);
          return;
        }
        if (!raw.includes("guard-socket")) return;
        if (top === "services" && (service === "sandbox-guard" || service === "sandbox-manager")) return;
        if (top === "volumes" && /^ {2}guard-socket:\s*(\{\s*\})?\s*$/.test(line)) return;
        leaks.push(`${at} (${top}${service ? `.${service}` : ""})`);
      });
    }
    check("GU1", "no compose file mounts the guard's socket volume in any service but the guard and the manager", leaks.length === 0, leaks.join(", "));
    check("GU1", "the audit line names the call, never a token or credential", env.lines.length > 0 && env.lines.every((l) => !l.includes(TOKEN) && !l.includes(CRED)), env.lines.at(-1));
    await env.close();
  }

  // --- GU2 to GU8: the recorded create bodies equal the fixtures. ---
  {
    const env = await setup({ env: PROJECT_ENV });
    for (const [id, limits, project] of [[UA, UA_LIMITS, false], [CA, CA_LIMITS, false], [PA, PA_LIMITS, true]]) {
      const created = await makeSandbox(env, id, spec(limits, project));
      check("GU2", `${id} is created`, created.answer.ok === true, JSON.stringify(created.answer));
    }
    const body = (id) => env.stub.requests.find((r) => r.method === "POST" && r.path.endsWith("/containers/create") && r.query.name === name(id))?.body;
    for (const id of [UA, CA, PA]) {
      const got = body(id);
      const want = FIXTURE[id];
      check("GU2", `${id}: mounts and paths`, same(got?.HostConfig?.Mounts, want.HostConfig.Mounts) && same(got?.Hostname, want.Hostname));
      check("GU3", `${id}: volumes (none but skill files, none for a User agent)`, same(got?.HostConfig?.Mounts?.filter((m) => m.Type === "volume"), want.HostConfig.Mounts?.filter((m) => m.Type === "volume")) && got?.Volumes === undefined);
      check("GU4", `${id}: privileges and security options`, same([got?.HostConfig?.Privileged, got?.HostConfig?.CapDrop, got?.HostConfig?.CapAdd, got?.HostConfig?.SecurityOpt, got?.HostConfig?.ReadonlyRootfs], [false, ["ALL"], undefined, ["no-new-privileges:true"], true]));
      check("GU5", `${id}: user and groups`, got?.User === want.User && got?.HostConfig?.GroupAdd === undefined);
      check("GU6", `${id}: namespaces and workspace`, same([got?.HostConfig?.IpcMode, got?.HostConfig?.CgroupnsMode, got?.HostConfig?.PidMode, got?.HostConfig?.UsernsMode, got?.HostConfig?.Tmpfs], ["private", "private", undefined, undefined, want.HostConfig.Tmpfs]));
      check("GU7", `${id}: limits and OOM`, same([got?.HostConfig?.Memory, got?.HostConfig?.MemorySwap, got?.HostConfig?.NanoCpus, got?.HostConfig?.PidsLimit, got?.HostConfig?.OomKillDisable, got?.Env], [want.HostConfig.Memory, want.HostConfig.MemorySwap, want.HostConfig.NanoCpus, want.HostConfig.PidsLimit, undefined, want.Env]));
      check("GU8", `${id}: network and aliases`, same([got?.HostConfig?.NetworkMode, got?.NetworkingConfig], [want.HostConfig.NetworkMode, want.NetworkingConfig]));
      check("GU8", `${id}: the whole body equals the fixture`, same(got, want), JSON.stringify(got).slice(0, 200));
    }
    const net = env.stub.requests.find((r) => r.path.endsWith("/networks/create") && r.body?.Name === name(UA))?.body;
    check("GU18", "the recorded network body equals its fixture", same(net, { Name: name(UA), Driver: "bridge", Internal: true, EnableIPv6: false, Labels: { "com.mindstone.sandbox": "1", "com.mindstone.install": INSTALL, "com.mindstone.sandbox.id": UA } }), JSON.stringify(net));

    // --- GU9: project for a ua- id, or for a second ca- id, is refused, with no create. ---
    const before = env.stub.requests.length;
    const uaProject = await env.call({ call: "createContainer", id: "ua-other", spec: spec(PA_LIMITS, true) });
    check("GU9", "project for a ua- id is refused", uaProject.answer.error === "project_not_allowed", JSON.stringify(uaProject.answer));
    const caProject = await env.call({ call: "createContainer", id: configuredAgentSandboxId("reviewer"), spec: spec(PA_LIMITS, true) });
    check("GU9", "project for a second ca- id is refused", caProject.answer.error === "project_not_allowed", JSON.stringify(caProject.answer));
    // A1 (#396 S5b): the refusal says what to do when the approved agent is the default agent by another name.
    check("GU9", "the project_not_allowed refusal says to re-run the installer with --project-agent default", caProject.answer.detail === "the project folder is mounted only for the agent the host approved (MINDSTONE_PROJECT_AGENT); if that agent is the default agent by another name, re-run the installer with --project-agent default", JSON.stringify(caProject.answer));
    check("GU9", "neither reached the engine", mutating(env.stub, before).length === 0, mutating(env.stub, before).join(", "));

    // --- GU16: remove stops, disconnects both, deletes the container, then the network. ---
    const from = env.stub.requests.length;
    const removed = await env.call({ call: "remove", id: UA });
    check("GU16", "remove answers removed", removed.answer.ok === true && removed.answer.removed === true, JSON.stringify(removed.answer));
    check("GU16", "remove's engine calls are stop, disconnect, disconnect, container delete, network delete", same(mutating(env.stub, from), ["POST /v1.47/containers/<id>/stop", "POST /v1.47/networks/<id>/disconnect", "POST /v1.47/networks/<id>/disconnect", "DELETE /v1.47/containers/<id>", "DELETE /v1.47/networks/<id>"]), mutating(env.stub, from).join(", "));
    const again = await env.call({ call: "remove", id: UA });
    check("GU16", "a second remove changes nothing", again.answer.ok === true && again.answer.removed === false, JSON.stringify(again.answer));
    await env.close();
  }

  // --- GU10: #618's project binds, eight .git spellings on a caseless folder, no mount point created. ---
  {
    const env = await setup({ env: { ...PROJECT_ENV, MINDSTONE_PROJECT_CASELESS: "1" } });
    await makeSandbox(env, PA, spec(PA_LIMITS, true));
    const mounts = env.stub.requests.find((r) => r.path.endsWith("/containers/create"))?.body?.HostConfig?.Mounts ?? [];
    const gits = mounts.filter((m) => m.Type === "bind" && m.Target !== "/workspace/project");
    check("GU10", "eight read-only .git spellings", gits.length === 8 && new Set(gits.map((m) => m.Target)).size === 8 && gits.every((m) => m.ReadOnly === true && m.Source === "/home/dev/game/.git"), JSON.stringify(gits.map((m) => m.Target)));
    check("GU10", "no bind creates its mount point", mounts.filter((m) => m.Type === "bind").every((m) => m.BindOptions?.CreateMountpoint === false));
    await env.close();
  }

  // --- GU11: connect attaches this install's gateway and egress only, found anew each time. ---
  {
    const env = await setup();
    await env.call({ call: "createNetwork", id: UA });
    const connected = await env.call({ call: "connect", id: UA });
    const netId = [...env.stub.networks.values()].find((n) => n.Name === name(UA)).Id;
    const members = () => [...env.stub.networks.get(netId).members].sort();
    check("GU11", "connect attaches exactly the gateway and egress", connected.answer.ok === true && same(members(), [env.ids.gateway, env.ids.egress].sort()), JSON.stringify(connected.answer));
    const egressBody = env.stub.requests.find((r) => r.path.endsWith("/connect") && r.body.Container === env.ids.egress)?.body;
    const gatewayBody = env.stub.requests.find((r) => r.path.endsWith("/connect") && r.body.Container === env.ids.gateway)?.body;
    check("GU11", "egress gets the alias egress and the gateway none", same(egressBody, { Container: env.ids.egress, EndpointConfig: { Aliases: ["egress"] } }) && same(gatewayBody, { Container: env.ids.gateway }));
    await env.call({ call: "disconnect", id: UA });
    const second = env.stub.addContainer("mindstone-gateway-2", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "False" });
    const two = await env.call({ call: "connect", id: UA });
    check("GU11", "two gateways: stack_not_running, nothing connected", two.answer.error === "stack_not_running" && members().length === 0, JSON.stringify(two.answer));
    env.stub.containers.delete(second);
    env.stub.containers.delete(env.ids.gateway);
    const none = await env.call({ call: "connect", id: UA });
    check("GU11", "no gateway: stack_not_running, nothing connected", none.answer.error === "stack_not_running" && members().length === 0, JSON.stringify(none.answer));
    const fresh = env.stub.addContainer("mindstone-gateway-1", { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "False" });
    const later = await env.call({ call: "connect", id: UA });
    await env.call({ call: "state" });
    check("GU11", "no gateway or egress id outlives the call that found it", env.guard.known.stack.size === 0, [...env.guard.known.stack].join(","));
    check("GU11", "a recreated gateway is connected by its new id", later.answer.ok === true && members().includes(fresh) && !members().includes(env.ids.gateway), JSON.stringify(later.answer));
    env.stub.addContainer("other-gateway", { "com.mindstone.stack": OTHER_INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "False" });
    await env.call({ call: "disconnect", id: UA });
    const mixed = await env.call({ call: "connect", id: UA });
    check("GU11", "another install's gateway is never connected", mixed.answer.ok === true && members().length === 2, JSON.stringify(members()));
    await env.close();
  }

  // --- GU11, one-offs: `docker compose run gateway ...` (the installer's, or one a killed run left stopped) makes a
  // container with the service's own labels, R5's included, and com.docker.compose.oneoff=True. Only the service's
  // container (oneoff=False) is this install's gateway. Each row reaches its state: the engine lists the one-off (the
  // lookup asks with all=true, so a stopped one is listed too) beside the service gateway, or alone. Only the one-off
  // rule makes them pass: without it (a) and (b) find two gateways and refuse stack_not_running, and (c) finds exactly
  // one, the one-off, and connects it.
  {
    const env = await setup();
    await env.call({ call: "createNetwork", id: UA });
    const netId = [...env.stub.networks.values()].find((n) => n.Name === name(UA)).Id;
    const members = () => [...env.stub.networks.get(netId).members].sort();
    const ONEOFF = { "com.mindstone.stack": INSTALL, "com.mindstone.stack.role": "gateway", "com.docker.compose.oneoff": "True" };
    const listedGateways = () => env.stub.requests.filter((r) => r.method === "GET" && r.path.endsWith("/containers/json") && String(r.query.filters ?? "").includes("role=gateway")).length;
    const running = env.stub.addContainer("mindstone-gateway-run-1a2b3c4d5e6f", ONEOFF);
    const beforeA = listedGateways();
    const a = await env.call({ call: "connect", id: UA });
    check("GU11", "a running one-off gateway beside the service one: connect attaches exactly the service gateway and egress",
      a.answer.ok === true && same(members(), [env.ids.gateway, env.ids.egress].sort()) && !members().includes(running) && listedGateways() > beforeA,
      `${JSON.stringify(a.answer)} members ${JSON.stringify(members())}`);
    await env.call({ call: "disconnect", id: UA });
    env.stub.containers.delete(running);
    const stopped = env.stub.addContainer("mindstone-gateway-run-6f5e4d3c2b1a", ONEOFF, "exited");
    const b = await env.call({ call: "connect", id: UA });
    check("GU11", "a stopped one-off gateway left beside the service one: connect attaches exactly the service gateway and egress",
      b.answer.ok === true && same(members(), [env.ids.gateway, env.ids.egress].sort()) && !members().includes(stopped),
      `${JSON.stringify(b.answer)} members ${JSON.stringify(members())}`);
    await env.call({ call: "disconnect", id: UA });
    const detached = members().length === 0;
    // (c), the control: exactly one one-off and no service gateway. The stopped one goes, so the count without the rule
    // is one (a pass), not two (a refusal this row would read as its own).
    env.stub.containers.delete(stopped);
    env.stub.containers.delete(env.ids.gateway);
    const only = env.stub.addContainer("mindstone-gateway-run-0a1b2c3d4e5f", ONEOFF);
    const c = await env.call({ call: "connect", id: UA });
    check("GU11", "only a one-off gateway (no service container): stack_not_running, nothing connected",
      detached && c.answer.ok === false && c.answer.error === "stack_not_running" && members().length === 0 && env.stub.containers.has(only),
      `${JSON.stringify(c.answer)} members ${JSON.stringify(members())} (detached before: ${detached})`);
    await env.close();
  }

  // --- GU12, GU17: an engine that can't be used makes every call engine_unsupported. ---
  for (const [row, what, stubOptions] of [
    ["GU12", "an engine that can't serve API 1.47", { versionStatus: 400 }],
    ["GU17", "an engine older than the CVE-2024-29018 fix", { version: "25.0.4" }],
    ["GU17", "an engine without swap accounting", { info: { MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: false, SecurityOptions: ["name=seccomp,profile=builtin"] } }],
    ["GU17", "an engine without a pids limit", { info: { MemoryLimit: true, PidsLimit: false, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=builtin"] } }],
    ["GU17", "an engine without seccomp", { info: { MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=apparmor"] } }],
    ["GU17", "an engine with seccomp unconfined", { info: { MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=unconfined"] } }],
    ["GU17", "an engine with a custom seccomp profile", { info: { MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=/etc/docker/seccomp.json"] } }],
    ["GU17", "an engine without the sandbox image", { image: "something-else" }],
  ]) {
    const env = await setup({ stub: stubOptions });
    const before = env.stub.requests.length;
    const answers = [];
    for (const body of [{ call: "createNetwork", id: UA }, { call: "list" }, { call: "remove", id: UA }]) answers.push((await env.call(body)).answer);
    const state = (await env.call({ call: "state" })).answer;
    check(row, `${what}: every call answers engine_unsupported`, answers.every((a) => a.error === "engine_unsupported"), JSON.stringify(answers[0]));
    check(row, `${what}: state says why`, state.ok === true && state.serving === false && typeof state.reason === "string" && state.reason.length > 0, JSON.stringify(state));
    check(row, `${what}: no engine request after the start`, env.stub.requests.length === before);
    await env.close();
  }
  {
    const env = await setup();
    const state = (await env.call({ call: "state" })).answer;
    check("GU17", "a good engine serves (positive control)", state.serving === true, JSON.stringify(state));
    for (const [what, s, code] of [
      ["memory above the ceiling", { ...spec(UA_LIMITS), limits: { ...UA_LIMITS, memoryMb: 4096 } }, "over_ceiling"],
      ["pids above the ceiling", { ...spec(UA_LIMITS), limits: { ...UA_LIMITS, pids: 4096 } }, "over_ceiling"],
      ["a workspace that breaks the memory rule", { ...spec(UA_LIMITS), limits: { ...UA_LIMITS, memoryMb: 1536, workspaceMb: 1024 } }, "limits_inconsistent"],
    ]) {
      const before = env.stub.requests.length;
      const { answer } = await env.call({ call: "createContainer", id: UA, spec: s });
      check("GU17", `${what} is refused by the guard (${code})`, answer.error === code && mutating(env.stub, before).length === 0, JSON.stringify(answer));
    }
    // The guard's own spec check, called directly: the call schema refuses these too, so only a direct call shows
    // that the guard checks them itself.
    for (const [what, s, pattern] of [
      ["a 65-character token hash", { ...spec(UA_LIMITS), tokenSha256: `${TOKEN}0` }, /token hash/],
      ["an upper-case token hash", { ...spec(UA_LIMITS), tokenSha256: TOKEN.toUpperCase() }, /token hash/],
      ["a 42-character credential", { ...spec(UA_LIMITS), egressCredential: CRED.slice(1) }, /credential/],
      ["a credential with padding", { ...spec(UA_LIMITS), egressCredential: `${CRED.slice(1)}=` }, /credential/],
      ["a fractional CPU limit", { ...spec(UA_LIMITS), limits: { ...UA_LIMITS, cpus: 1.5 } }, /cpus/],
    ]) {
      try { assertSpec(env.config, UA, s); fail("GU17", `${what} is refused by the guard's own spec check`, "accepted"); }
      catch (error) { check("GU17", `${what} is refused by the guard's own spec check`, pattern.test(error.message), error.message); }
    }
    await env.close();
  }

  // --- GU13: a create with warnings is removed and fails limits_not_enforced. ---
  {
    const env = await setup({ stub: { createWarnings: ["Your kernel does not support swap limit capabilities"] } });
    await env.call({ call: "createNetwork", id: UA });
    const { answer } = await env.call({ call: "createContainer", id: UA, spec: spec(UA_LIMITS) });
    check("GU13", "a create with a warning fails limits_not_enforced", answer.error === "limits_not_enforced", JSON.stringify(answer));
    check("GU13", "and the container it made is removed", [...env.stub.containers.values()].every((c) => c.name !== name(UA)));
    await env.close();
  }

  // --- GU14: only this install's objects, checked by inspect before every act. ---
  {
    const env = await setup();
    env.stub.addContainer(name(UA), { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": UA }, "exited");
    env.stub.addNetwork("other-sbx-ua-x", { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": "ua-x" });
    env.stub.addVolume("other-volume", { "com.mindstone.install": OTHER_INSTALL });
    const list = (await env.call({ call: "list" })).answer;
    check("GU14", "list shows no other install's containers, networks or volumes", list.ok === true && list.containers.length === 0 && list.networks.length === 0 && list.volumes.length === 0, JSON.stringify(list).slice(0, 200));
    const before = env.stub.requests.length;
    const removed = (await env.call({ call: "remove", id: UA })).answer;
    check("GU14", "remove leaves another install's sandbox", removed.ok === true && removed.removed === false && mutating(env.stub, before).length === 0, JSON.stringify(removed));
    const orphan = (await env.call({ call: "removeOrphan", kind: "volume", name: "other-volume" })).answer;
    check("GU14", "removeOrphan of a name the guard didn't list is refused", orphan.ok === false && env.stub.volumes.has("other-volume"), JSON.stringify(orphan));
    // A sandbox of this install whose labels read as another's on inspect: every act stops before the engine acts.
    await makeSandbox(env, CA, spec(CA_LIMITS));
    const cid = [...env.stub.containers.values()].find((c) => c.name === name(CA)).Id;
    const nid = [...env.stub.networks.values()].find((n) => n.Name === name(CA)).Id;
    env.stub.knobs.inspectLabels.set(cid, { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": CA });
    env.stub.knobs.inspectLabels.set(nid, { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": CA });
    env.stub.containers.get(cid).State = "exited";
    const stackOn = [...env.stub.networks.values()].find((n) => n.Name === name(CA)).members;
    for (const act of ["start", "connect", "disconnect", "remove"]) {
      // For connect, the gateway and egress start detached, so a connect that skipped the inspect would act at once.
      if (act === "connect") { stackOn.delete(env.ids.gateway); stackOn.delete(env.ids.egress); }
      const from = env.stub.requests.length;
      const { answer } = await env.call({ call: act, id: CA });
      if (act === "connect") { stackOn.add(env.ids.gateway); stackOn.add(env.ids.egress); }
      check("GU14", `${act} checks the labels by inspect first`, answer.error === "not_this_install" && mutating(env.stub, from).length === 0, `${JSON.stringify(answer)} ${mutating(env.stub, from).join(",")}`);
    }
    env.stub.knobs.inspectLabels.set(cid, { "com.mindstone.sandbox": "1", "com.mindstone.install": INSTALL, "com.mindstone.sandbox.id": "ua-someone-else" });
    const from = env.stub.requests.length;
    const swapped = (await env.call({ call: "start", id: CA })).answer;
    check("GU14", "start refuses a container labeled for another sandbox id", swapped.error === "not_this_install" && mutating(env.stub, from).length === 0, JSON.stringify(swapped));
    await env.close();
  }

  // --- GU14 with an engine that ignores the label filter: the guard's own checks, not the engine's filter. ---
  {
    const env = await setup({ stub: { ignoreFilters: true } });
    const other = { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL, "com.mindstone.sandbox.id": "ua-x" };
    env.stub.addContainer("other-sbx-ua-x", other, "exited");
    env.stub.addContainer("mindstone-not-a-sandbox", { "com.mindstone.install": INSTALL }, "exited");
    env.stub.addNetwork("mindstone-not-a-sandbox", { "com.mindstone.install": INSTALL });
    env.stub.addNetwork("other-sbx-ua-x", other);
    env.stub.addVolume("other-volume", { "com.mindstone.install": OTHER_INSTALL });
    const list = (await env.call({ call: "list" })).answer;
    check("GU14", "an engine that ignores the label filter: list still shows only this install's", list.ok === true && list.containers.length === 0 && list.networks.length === 0 && list.volumes.length === 0, JSON.stringify(list).slice(0, 200));
    check("GU14", "list leaves out this install's objects that aren't sandboxes", list.ok === true && ![...list.containers, ...list.networks].some((o) => o.name === "mindstone-not-a-sandbox"), JSON.stringify(list).slice(0, 200));
    const mine = { "com.mindstone.sandbox": "1", "com.mindstone.install": INSTALL, "com.mindstone.sandbox.id": "ua-orphan" };
    const oc = env.stub.addContainer("mindstone-sbx-ua-orphan", mine, "exited");
    const on = env.stub.addNetwork("mindstone-sbx-ua-orphan", mine);
    env.stub.addVolume("mindstone-orphan-vol", { "com.mindstone.install": INSTALL });
    await env.call({ call: "list" });
    for (const k of [oc, on, "volume:mindstone-orphan-vol"]) env.stub.knobs.inspectLabels.set(k, { "com.mindstone.sandbox": "1", "com.mindstone.install": OTHER_INSTALL });
    for (const [kind, nm] of [["container", "mindstone-sbx-ua-orphan"], ["network", "mindstone-sbx-ua-orphan"], ["volume", "mindstone-orphan-vol"]]) {
      const from = env.stub.requests.length;
      const { answer } = await env.call({ call: "removeOrphan", kind, name: nm });
      check("GU14", `removeOrphan of a ${kind} checks its labels by inspect first`, answer.error === "not_this_install" && mutating(env.stub, from).length === 0, JSON.stringify(answer));
    }
    await env.close();
  }

  // --- The gateway stopped, a second connect, the network ceiling and the engine's class for the project folder. ---
  {
    const env = await setup({ env: { MINDSTONE_SANDBOX_MAX_RUNNING: "2" } });
    await makeSandbox(env, UA, spec(UA_LIMITS));
    const again = (await env.call({ call: "connect", id: UA })).answer;
    check("GU11", "a second connect leaves the gateway and egress attached (the engine refuses a second attach)", again.ok === true, JSON.stringify(again));
    env.stub.containers.get(env.ids.gateway).State = "exited";
    const from = env.stub.requests.length;
    const removed = (await env.call({ call: "remove", id: UA })).answer;
    check("GU16", "remove disconnects a stopped gateway too, then deletes the network", removed.ok === true && mutating(env.stub, from).filter((c) => c.endsWith("/disconnect")).length === 2 && [...env.stub.networks.values()].every((n) => n.Name !== name(UA)), `${JSON.stringify(removed)} ${mutating(env.stub, from).join(", ")}`);
    // A gateway connected while it was stopped: its inspect names the network without its id.
    await env.call({ call: "createNetwork", id: CA });
    await env.call({ call: "connect", id: CA });
    const fromStopped = env.stub.requests.length;
    const removedStopped = (await env.call({ call: "remove", id: CA })).answer;
    check("GU16", "remove disconnects a gateway connected while it was stopped", removedStopped.ok === true && mutating(env.stub, fromStopped).filter((c) => c.endsWith("/disconnect")).length === 2 && [...env.stub.networks.values()].every((n) => n.Name !== name(CA)), `${JSON.stringify(removedStopped)} ${mutating(env.stub, fromStopped).join(", ")}`);
    env.stub.containers.get(env.ids.gateway).State = "running";
    await env.call({ call: "createNetwork", id: UA });
    await env.call({ call: "createNetwork", id: CA });
    const before = env.stub.requests.length;
    const third = (await env.call({ call: "createNetwork", id: "ua-third" })).answer;
    check("GU17", "the guard refuses a network past the host's ceiling on its own count", third.error === "over_ceiling" && mutating(env.stub, before).length === 0, JSON.stringify(third));
    await env.close();
  }
  for (const [what, info] of [
    ["a rootless engine", { OSType: "linux", MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=builtin", "name=rootless"] }],
    ["an engine with user namespaces remapped", { OSType: "linux", MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=builtin", "name=userns"] }],
    ["an engine of Windows containers", { OSType: "windows", MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true, SecurityOptions: ["name=seccomp,profile=builtin"] }],
  ]) {
    const env = await setup({ env: PROJECT_ENV, stub: { info } });
    await env.call({ call: "createNetwork", id: PA });
    const before = env.stub.requests.length;
    const project = (await env.call({ call: "createContainer", id: PA, spec: spec(PA_LIMITS, true) })).answer;
    check("GU9", `${what}: the project folder is refused`, project.error === "project_not_allowed" && mutating(env.stub, before).length === 0, JSON.stringify(project));
    await env.call({ call: "createNetwork", id: CA });
    const plain = (await env.call({ call: "createContainer", id: CA, spec: spec(CA_LIMITS) })).answer;
    check("GU9", `${what}: a sandbox without the project folder is still made`, plain.ok === true, JSON.stringify(plain));
    await env.close();
  }
  {
    const { problems } = loadGuardConfig({ ...baseEnv("/dev/null"), ...PROJECT_ENV, MINDSTONE_SANDBOX_RUNTIME: "runsc" });
    check("GU17", "gVisor with a project folder is refused at start (not measured)", problems.some((p) => p.startsWith("MINDSTONE_SANDBOX_RUNTIME")), problems.join(", "));
    const { problems: none } = loadGuardConfig({ ...baseEnv("/dev/null"), MINDSTONE_SANDBOX_RUNTIME: "runsc" });
    check("GU17", "gVisor without a project folder is accepted", none.length === 0, none.join(", "));
  }

  // --- Contract version 3: state gives the approved project folder's identity, never its path. ---
  {
    const env = await setup({ env: PROJECT_ENV });
    const state = (await env.call({ call: "state" })).answer;
    check("GU21", "state gives the approved project folder's identity (MINDSTONE_PROJECT_ID), never its path", state.projectId === PROJECT_ENV.MINDSTONE_PROJECT_ID && !JSON.stringify(state).includes(PROJECT_ENV.MINDSTONE_PROJECT_DIR), JSON.stringify(state));
    await env.close();
    // MINDSTONE_PROJECT_ID without a folder (compose passes it empty or stale): no approval, so no identity.
    const unapproved = await setup({ env: { MINDSTONE_PROJECT_ID: PROJECT_ENV.MINDSTONE_PROJECT_ID } });
    const bare = (await unapproved.call({ call: "state" })).answer;
    check("GU21", "state gives no project identity when the host approved no folder, even with MINDSTONE_PROJECT_ID set", bare.ok === true && bare.serving === true && !("projectId" in bare), JSON.stringify(bare));
    await unapproved.close();
    const idle = await setup({ env: PROJECT_ENV, stub: { versionStatus: 400 } });
    const down = (await idle.call({ call: "state" })).answer;
    check("GU21", "state gives no project identity while the guard doesn't serve", down.ok === true && down.serving === false && !("projectId" in down), JSON.stringify(down));
    await idle.close();
  }

  // --- Contract version 3: start starts only what this guard just created, once. ---
  {
    let clock = 1_000_000;
    const env = await setup({ now: () => clock });
    const startOf = async (id) => { const from = env.stub.requests.length; const { answer } = await env.call({ call: "start", id }); return { answer, acts: mutating(env.stub, from) }; };
    const created = await makeSandbox(env, UA, spec(UA_LIMITS));
    const firstStart = env.stub.requests.filter((r) => r.path.endsWith("/start")).length;
    check("GU14", "create then start in one ensure: the container starts", created.answer.ok === true && firstStart === 1 && [...env.stub.containers.values()].find((c) => c.name === name(UA))?.State === "running", `${JSON.stringify(created.answer)} starts ${firstStart}`);
    let got = await startOf(UA);
    check("GU14", "start twice: the second is refused (start_not_allowed), nothing sent", got.answer.error === "start_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    [...env.stub.containers.values()].find((c) => c.name === name(UA)).State = "exited";
    got = await startOf(UA);
    check("GU14", "a stopped container from an earlier ensure is refused (start_not_allowed), nothing sent", got.answer.error === "start_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    await env.call({ call: "createNetwork", id: CA });
    await env.call({ call: "connect", id: CA });
    await env.call({ call: "createContainer", id: CA, spec: spec(CA_LIMITS) });
    const other = createGuard({ config: env.config, log: () => {}, now: () => clock });
    await other.start();
    const from = env.stub.requests.length;
    const otherAnswer = await other.handle({ call: "start", id: CA });
    check("GU14", "a container another guard process created is refused (start_not_allowed), nothing sent", otherAnswer.error === "start_not_allowed" && mutating(env.stub, from).length === 0, JSON.stringify(otherAnswer));
    clock += 300_000;
    got = await startOf(CA);
    check("GU14", "the guard that created it starts it within 10 minutes", got.answer.ok === true && got.acts.some((a) => a.endsWith("/start")), JSON.stringify(got));
    const firstCa = [...env.stub.containers.values()].find((c) => c.name === name(CA))?.Id;
    const removedCa = (await env.call({ call: "remove", id: CA })).answer;
    await env.call({ call: "createNetwork", id: CA });
    await env.call({ call: "connect", id: CA });
    const againCa = (await env.call({ call: "createContainer", id: CA, spec: spec(CA_LIMITS) })).answer;
    check("GU14", "the container is removed and created again, as a new one", removedCa.removed === true && againCa.ok === true && againCa.containerId !== firstCa, `${JSON.stringify(removedCa)} ${JSON.stringify(againCa)}`);
    clock += 601_000;
    got = await startOf(CA);
    check("GU14", "a container created more than 10 minutes ago is refused (start_not_allowed), nothing sent", got.answer.error === "start_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    await env.close();
  }

  // --- Contract version 3: start checks the project label and the bind's host folder against the approval now. ---
  {
    const env = await setup({ env: PROJECT_ENV });
    await env.call({ call: "createNetwork", id: PA });
    await env.call({ call: "connect", id: PA });
    await env.call({ call: "createContainer", id: PA, spec: spec(PA_LIMITS, true) });
    const paStarted = (await env.call({ call: "start", id: PA })).answer;
    check("GU14", "the project agent's container this guard just created, for the approval it gives now, starts", paStarted.ok === true, JSON.stringify(paStarted));
    const pa = [...env.stub.containers.values()].find((c) => c.name === name(PA));
    const startPa = async () => { const from = env.stub.requests.length; const { answer } = await env.call({ call: "start", id: PA }); return { answer, acts: mutating(env.stub, from) }; };
    pa.State = "exited";
    let got = await startPa();
    check("GU14", "start refuses the project agent's stopped container from an earlier ensure, even for the approval the host gives now (start_not_allowed)", got.answer.error === "start_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    pa.State = "exited";
    env.stub.knobs.inspectLabels.set(pa.Id, { ...pa.Labels, "com.mindstone.sandbox.project": "native-linux:1:1" });
    got = await startPa();
    env.stub.knobs.inspectLabels.delete(pa.Id);
    check("GU14", "start refuses a container made for another approval", got.answer.error === "project_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    const realEnv = pa.body.Env;
    pa.body.Env = realEnv.map((line) => (line.startsWith("SANDBOX_PROJECT_HOST_DIR=") ? "SANDBOX_PROJECT_HOST_DIR=/home/dev/old-game" : line));
    got = await startPa();
    pa.body.Env = realEnv;
    check("GU14", "start refuses a project container whose bind was made from another host folder", got.answer.error === "project_not_allowed" && got.acts.length === 0, JSON.stringify(got));
    // The same folder approved for another agent: a guard started with MINDSTONE_PROJECT_AGENT=reviewer, same engine.
    const { config: movedConfig } = loadGuardConfig({ ...baseEnv(env.config.engineSocket), ...PROJECT_ENV, MINDSTONE_PROJECT_AGENT: "reviewer" });
    const moved = createGuard({ config: movedConfig, log: () => {} });
    await moved.start();
    const fromMoved = env.stub.requests.length;
    const movedAnswer = await moved.handle({ call: "start", id: PA });
    check("GU14", "start refuses the project container of an agent the approval has moved away from", movedAnswer.error === "project_not_allowed" && mutating(env.stub, fromMoved).length === 0, JSON.stringify(movedAnswer));
    await env.close();
    const withdrawn = await setup();
    withdrawn.stub.addContainer(name(PA), labels(PA, PA_LIMITS, PROJECT_ENV.MINDSTONE_PROJECT_ID), "exited");
    const from = withdrawn.stub.requests.length;
    const refused = (await withdrawn.call({ call: "start", id: PA })).answer;
    check("GU14", "with the approval withdrawn, start refuses a container made for it", refused.error === "project_not_allowed" && mutating(withdrawn.stub, from).length === 0, JSON.stringify(refused));
    await withdrawn.close();
  }

  // --- Contract version 2: egress's address and subnet, read from the engine for that network only; the image id. ---
  {
    const env = await setup();
    const state = (await env.call({ call: "state" })).answer;
    check("GU21", "state gives the image id the guard pinned", state.imageId === IMAGE_ID, JSON.stringify(state));
    await env.call({ call: "createNetwork", id: UA });
    const connected = (await env.call({ call: "connect", id: UA })).answer;
    const net = [...env.stub.networks.values()].find((n) => n.Name === name(UA));
    const want = `${net.subnet.split(".").slice(0, 3).join(".")}.${net.addresses.get(env.ids.egress)}`;
    check("GU21", "connect gives egress's address on that network and the network's subnet", connected.egressAddress === want && connected.networkSubnet === net.subnet, JSON.stringify(connected));
    const listed = (await env.call({ call: "list" })).answer.networks.find((n) => n.name === name(UA));
    check("GU21", "list gives each network's egress address", listed?.egressAddress === want && listed?.networkSubnet === net.subnet, JSON.stringify(listed));
    await env.call({ call: "createNetwork", id: CA });
    await env.call({ call: "connect", id: CA });
    const other = [...env.stub.networks.values()].find((n) => n.Name === name(CA));
    const otherAddress = (await env.call({ call: "list" })).answer.networks.find((n) => n.name === name(CA))?.egressAddress;
    check("GU21", "each network's address is read from that network", otherAddress === `${other.subnet.split(".").slice(0, 3).join(".")}.${other.addresses.get(env.ids.egress)}` && otherAddress !== want, String(otherAddress));
    for (const [what, ipam] of [["an IPv6-only network", "ipv6only"], ["a network with two IPv4 subnets", "twoIpv4"], ["an address outside the network's subnet", "outside"]]) {
      env.stub.knobs.networkIpam = ipam;
      await env.call({ call: "disconnect", id: UA });
      const answer = (await env.call({ call: "connect", id: UA })).answer;
      const inList = (await env.call({ call: "list" })).answer.networks.find((n) => n.name === name(UA));
      check("GU21", `${what}: no address, never a guess`, answer.ok === true && answer.egressAddress === undefined && answer.networkSubnet === undefined && inList?.egressAddress === undefined, JSON.stringify(answer));
    }
    env.stub.knobs.networkIpam = "normal";
    await env.close();
  }

  // --- GU15: assertSandboxBody refuses one change per key, and a template that breaks an invariant. ---
  {
    const { config } = loadGuardConfig({ ...baseEnv("/dev/null"), ...PROJECT_ENV });
    const ctxFor = (id, s) => ({ config, id, spec: s, imageId: IMAGE_ID });
    const s = spec(CA_LIMITS);
    const template = buildContainerBody(config, CA, s, IMAGE_ID);
    let threw = 0;
    try { assertSandboxBody(template, template, ctxFor(CA, s)); ok("GU15", "the template itself passes (positive control)"); }
    catch (error) { fail("GU15", "the template itself passes (positive control)", error.message); }
    const CONTAINER_CONFIG = ["Hostname", "Domainname", "User", "AttachStdin", "AttachStdout", "AttachStderr", "ExposedPorts", "Tty", "OpenStdin", "StdinOnce", "Env", "Cmd", "Healthcheck", "ArgsEscaped", "Image", "Volumes", "WorkingDir", "Entrypoint", "NetworkDisabled", "MacAddress", "OnBuild", "Labels", "StopSignal", "StopTimeout", "Shell"];
    const HOST_AND_RESOURCES = ["CpuShares", "Memory", "CgroupParent", "BlkioWeight", "BlkioWeightDevice", "BlkioDeviceReadBps", "BlkioDeviceWriteBps", "BlkioDeviceReadIOps", "BlkioDeviceWriteIOps", "CpuPeriod", "CpuQuota", "CpuRealtimePeriod", "CpuRealtimeRuntime", "CpusetCpus", "CpusetMems", "Devices", "DeviceCgroupRules", "DeviceRequests", "KernelMemoryTCP", "MemoryReservation", "MemorySwap", "MemorySwappiness", "NanoCpus", "OomKillDisable", "Init", "PidsLimit", "Ulimits", "CpuCount", "CpuPercent", "IOMaximumIOps", "IOMaximumBandwidth", "Binds", "ContainerIDFile", "LogConfig", "NetworkMode", "PortBindings", "RestartPolicy", "AutoRemove", "VolumeDriver", "VolumesFrom", "Mounts", "ConsoleSize", "Annotations", "CapAdd", "CapDrop", "CgroupnsMode", "Dns", "DnsOptions", "DnsSearch", "ExtraHosts", "GroupAdd", "IpcMode", "Cgroup", "Links", "OomScoreAdj", "PidMode", "Privileged", "PublishAllPorts", "ReadonlyRootfs", "SecurityOpt", "StorageOpt", "Tmpfs", "UTSMode", "UsernsMode", "ShmSize", "Sysctls", "Runtime", "Isolation", "MaskedPaths", "ReadonlyPaths"];
    const ENDPOINT_SETTINGS = ["IPAMConfig", "Links", "MacAddress", "Aliases", "DriverOpts", "GwPriority", "NetworkID", "EndpointID", "Gateway", "IPAddress", "IPPrefixLen", "IPv6Gateway", "GlobalIPv6Address", "GlobalIPv6PrefixLen", "DNSNames"];
    const changes = [
      ...CONTAINER_CONFIG.map((key) => [`ContainerConfig.${key}`, (b) => { b[key] = b[key] === undefined ? "x" : (typeof b[key] === "string" ? `${b[key]}x` : null); }]),
      ...HOST_AND_RESOURCES.map((key) => [`HostConfig.${key}`, (b) => { b.HostConfig[key] = b.HostConfig[key] === undefined ? 1 : (typeof b.HostConfig[key] === "number" ? b.HostConfig[key] + 1 : null); }]),
      ...ENDPOINT_SETTINGS.map((key) => [`EndpointSettings.${key}`, (b) => { b.NetworkingConfig.EndpointsConfig[name(CA)][key] = key === "Aliases" ? [`sbx-${CA}`, "other"] : "x"; }]),
    ];
    for (const [what, change] of changes) {
      const body = clone(template);
      change(body);
      try { assertSandboxBody(body, template, ctxFor(CA, s)); fail("GU15", `${what} changed is refused`, "accepted"); }
      catch { threw += 1; }
    }
    check("GU15", `every one of ${changes.length} key changes is refused`, threw === changes.length, `${threw}/${changes.length}`);
    // A template that itself breaks an invariant: (a) passes, since body and template agree, so only (b) can refuse it.
    const broken = [
      ["the approval's project label on a configured agent that isn't the project agent", (b) => { b.Labels["com.mindstone.sandbox.project"] = "native-linux:2049:131074"; }],
      ["Env gains NODE_OPTIONS", (b) => { b.Env.push("NODE_OPTIONS=--require=/workspace/x.js"); }],
      ["User root", (b) => { b.User = "root"; }],
      ["User 0:0", (b) => { b.User = "0:0"; }],
      ["Privileged", (b) => { b.HostConfig.Privileged = true; }],
      ["CapAdd", (b) => { b.HostConfig.CapAdd = ["SYS_ADMIN"]; }],
      ["Binds", (b) => { b.HostConfig.Binds = ["/:/host"]; }],
      ["GroupAdd 1000", (b) => { b.HostConfig.GroupAdd = ["1000"]; }],
      ["MaskedPaths empty", (b) => { b.HostConfig.MaskedPaths = []; }],
      ["OomKillDisable", (b) => { b.HostConfig.OomKillDisable = true; }],
      ["PidMode host", (b) => { b.HostConfig.PidMode = "host"; }],
      ["IpcMode empty", (b) => { b.HostConfig.IpcMode = ""; }],
      ["seccomp unconfined", (b) => { b.HostConfig.SecurityOpt = ["seccomp=unconfined", "no-new-privileges:true"]; }],
      ["swap above memory", (b) => { b.HostConfig.MemorySwap = b.HostConfig.Memory * 2; }],
      ["another sandbox's network", (b) => { b.HostConfig.NetworkMode = name(UA); }],
      ["another image", (b) => { b.Image = `sha256:${"b".repeat(64)}`; }],
      ["a runtime the host didn't choose", (b) => { b.HostConfig.Runtime = "runsc"; }],
      ["the project bind on a configured agent that isn't the project agent", (b) => { b.HostConfig.Mounts.push({ Type: "bind", Source: "/home/dev/game", Target: "/workspace/project", ReadOnly: false, BindOptions: { CreateMountpoint: false } }); }],
      ["a writable skill-files mount", (b) => { b.HostConfig.Mounts[0].ReadOnly = false; }],
      ["an executable /tmp", (b) => { b.HostConfig.Tmpfs["/tmp"] = "rw,exec,nosuid,nodev,size=512m,mode=1777"; }],
      ["Entrypoint", (b) => { b.Entrypoint = ["sh"]; }],
      ["Cmd", (b) => { b.Cmd = ["sleep", "infinity"]; }],
      ["top-level Volumes", (b) => { b.Volumes = { "/data": {} }; }],
      ["an extra label", (b) => { b.Labels["com.docker.compose.project"] = "mindstone"; }],
      ["another sandbox's network in NetworkingConfig", (b) => { b.NetworkingConfig = { EndpointsConfig: { [name(PA)]: { Aliases: [`sbx-${PA}`] } } }; }],
      ["another sandbox's alias", (b) => { b.NetworkingConfig.EndpointsConfig[name(CA)].Aliases = [`sbx-${PA}`]; }],
      ["CapDrop emptied", (b) => { b.HostConfig.CapDrop = []; }],
      ["a writable root", (b) => { b.HostConfig.ReadonlyRootfs = false; }],
      ["CgroupnsMode host", (b) => { b.HostConfig.CgroupnsMode = "host"; }],
      ["no init", (b) => { b.HostConfig.Init = false; }],
      ["a restart policy", (b) => { b.HostConfig.RestartPolicy = { Name: "always" }; }],
      ["IpcMode host", (b) => { b.HostConfig.IpcMode = "host"; }],
      ["UsernsMode host", (b) => { b.HostConfig.UsernsMode = "host"; }],
      ["UTSMode host", (b) => { b.HostConfig.UTSMode = "host"; }],
      ["a device", (b) => { b.HostConfig.Devices = [{ PathOnHost: "/dev/kmsg", PathInContainer: "/dev/kmsg", CgroupPermissions: "r" }]; }],
      ["Sysctls", (b) => { b.HostConfig.Sysctls = { "net.ipv4.ip_forward": "1" }; }],
      ["VolumeDriver", (b) => { b.HostConfig.VolumeDriver = "local"; }],
      ["ReadonlyPaths empty", (b) => { b.HostConfig.ReadonlyPaths = []; }],
      ["ExtraHosts", (b) => { b.HostConfig.ExtraHosts = ["host.docker.internal:host-gateway"]; }],
      ["OomScoreAdj", (b) => { b.HostConfig.OomScoreAdj = -1000; }],
      ["memory other than the spec's", (b) => { b.HostConfig.Memory += 1048576; b.HostConfig.MemorySwap = b.HostConfig.Memory; }],
      ["CPUs other than the spec's", (b) => { b.HostConfig.NanoCpus = 1000000000; }],
      ["pids other than the spec's", (b) => { b.HostConfig.PidsLimit = 4096; }],
      ["another token hash", (b) => { b.Env[0] = `SANDBOX_TOKEN_SHA256=${"0".repeat(64)}`; }],
      ["another credential", (b) => { b.Env[4] = `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${"B".repeat(43)}`; }],
      ["another egress proxy", (b) => { b.Env[3] = "MINDSTONE_SANDBOX_EGRESS_PROXY=http://attacker:3128"; }],
      ["a variable named twice", (b) => { b.Env[3] = b.Env[0]; }],
      // Contract version 2: the sandbox's own id, never another's, and never in the credential's place.
      ["another sandbox's id in MINDSTONE_SANDBOX_ID", (b) => { b.Env[5] = `MINDSTONE_SANDBOX_ID=${PA}`; }],
      ["no MINDSTONE_SANDBOX_ID", (b) => { b.Env.splice(5, 1); }],
      ["the sandbox id in the credential's place", (b) => { b.Env[4] = `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${CA}`; }],
      ["the guard's socket volume mounted", (b) => { b.HostConfig.Mounts.push({ Type: "volume", Source: "mindstone_guard-socket", Target: "/run/mindstone-guard", ReadOnly: false }); }],
    ];
    // Each must be refused by an R4 rule by name: a TypeError, or any other throw, is not a refusal.
    const refusedByR4 = (error) => error?.code === "invalid_call" && /^R4(b)? /.test(error.message);
    for (const [what, change] of broken) {
      const body = clone(template);
      change(body);
      try { assertSandboxBody(body, body, ctxFor(CA, s)); fail("GU15", `a template with ${what} is refused by the invariants`, "accepted"); }
      catch (error) { check("GU15", `a template with ${what} is refused by the invariants`, refusedByR4(error), error.message); }
    }
    const withGuardSocket = clone(template);
    // At /skills, read-only, so only the rule on the volume's source can refuse it.
    withGuardSocket.HostConfig.Mounts = [{ Type: "volume", Source: "mindstone_guard-socket", Target: "/skills", ReadOnly: true }];
    check("GU15", "a create body that mounts the guard's socket volume is refused by the engine schema", !validateEngineRequest({ method: "POST", path: `${API}/containers/create`, query: { name: name(CA) }, body: withGuardSocket }).valid);
    const paSpec = spec(PA_LIMITS, true);
    const paTemplate = buildContainerBody(config, PA, paSpec, IMAGE_ID);
    for (const [what, change] of [
      ["another host folder in SANDBOX_PROJECT_HOST_DIR", (b) => { b.Env[8] = "SANDBOX_PROJECT_HOST_DIR=/home/dev/other"; }],
      ["another folder identity in SANDBOX_PROJECT_EXPECT", (b) => { b.Env[9] = "SANDBOX_PROJECT_EXPECT=native-linux:1:1"; }],
      ["a writable .git", (b) => { b.HostConfig.Mounts[2].ReadOnly = false; }],
      ["a .git bind left out", (b) => { b.HostConfig.Mounts.splice(2, 1); }],
      ["another folder bound", (b) => { b.HostConfig.Mounts[1].Source = "/"; }],
      ["another user", (b) => { b.User = "1000:1000"; }],
      ["another project label", (b) => { b.Labels["com.mindstone.sandbox.project"] = "native-linux:1:1"; }],
      ["the project label none", (b) => { b.Labels["com.mindstone.sandbox.project"] = "none"; }],
    ]) {
      const body = clone(paTemplate);
      change(body);
      try { assertSandboxBody(body, body, ctxFor(PA, paSpec)); fail("GU15", `the project agent's template with ${what} is refused by the invariants`, "accepted"); }
      catch (error) { check("GU15", `the project agent's template with ${what} is refused by the invariants`, refusedByR4(error), error.message); }
    }
    const uaSpec = spec(UA_LIMITS);
    const uaTemplate = buildContainerBody(config, UA, uaSpec, IMAGE_ID);
    for (const [what, change] of [["a project label", (b) => { b.Labels["com.mindstone.sandbox.project"] = "native-linux:2049:131074"; }], ["skill files", (b) => { b.HostConfig.Mounts = [clone(SKILLS)]; }], ["/scratch", (b) => { b.HostConfig.Tmpfs["/scratch"] = "rw,exec,nosuid,nodev,size=1024m,uid=1000,gid=1000,mode=0700"; }], ["a configured agent's default timeout", (b) => { b.Env[1] = "SANDBOX_DEFAULT_TIMEOUT_SECONDS=1"; }]]) {
      const body = clone(uaTemplate);
      change(body);
      try { assertSandboxInvariants(body, { config, id: UA, spec: uaSpec, imageId: IMAGE_ID }); fail("GU15", `a User agent's body with ${what} is refused by the invariants`, "accepted"); }
      catch (error) { check("GU15", `a User agent's body with ${what} is refused by the invariants`, refusedByR4(error), error.message); }
    }
  }

  // --- GU18: assertNetworkBody refuses one change per NetworkCreateRequest key. ---
  {
    const { config } = loadGuardConfig(baseEnv("/dev/null"));
    const template = buildNetworkBody(config, UA);
    const KEYS = { Name: "other", CheckDuplicate: true, Driver: "macvlan", Scope: "swarm", Internal: false, Attachable: true, Ingress: true, ConfigOnly: true, ConfigFrom: { Network: "x" }, IPAM: { Config: [{ Subnet: "192.168.1.0/24" }] }, EnableIPv4: true, EnableIPv6: true, Options: { "com.docker.network.bridge.enable_ip_masquerade": "true" }, Labels: { "com.mindstone.install": OTHER_INSTALL } };
    let threw = 0;
    for (const [key, value] of Object.entries(KEYS)) {
      const body = { ...clone(template), [key]: value };
      try { assertNetworkBody(body, template, config, UA); fail("GU18", `network ${key} changed is refused`, "accepted"); }
      catch { threw += 1; }
    }
    check("GU18", `every one of ${Object.keys(KEYS).length} network key changes is refused`, threw === Object.keys(KEYS).length);
    const internalOff = { ...clone(template), Internal: false };
    try { assertNetworkBody(internalOff, internalOff, config, UA); fail("GU18", "a template with Internal false is refused by the invariants", "accepted"); }
    catch (error) { check("GU18", "a template with Internal false is refused by the invariants", error?.code === "invalid_call" && /^R4b Internal/.test(error.message), error.message); }
  }

  // --- GU16 (orphans), and GU19: the one sink. ---
  {
    const env = await setup();
    await makeSandbox(env, UA, spec(UA_LIMITS));
    const cid = [...env.stub.containers.values()].find((c) => c.name === name(UA)).Id;
    env.stub.containers.delete(cid);
    for (const n of env.stub.networks.values()) n.members.delete(cid);
    const list = (await env.call({ call: "list" })).answer;
    const from = env.stub.requests.length;
    const orphan = (await env.call({ call: "removeOrphan", kind: "network", name: name(UA) })).answer;
    check("GU16", "removeOrphan on a network disconnects the gateway and egress, then deletes it", orphan.ok === true && orphan.removed === true && same(mutating(env.stub, from), ["POST /v1.47/networks/<id>/disconnect", "POST /v1.47/networks/<id>/disconnect", "DELETE /v1.47/networks/<id>"]), `${JSON.stringify(orphan)} ${mutating(env.stub, from).join(", ")} ${list.networks.length}`);
    await env.close();
  }
  {
    const engineSocket = sock("engine");
    const stub = await startStubEngine(engineSocket);
    const { config } = loadGuardConfig(baseEnv(engineSocket));
    const known = { sandbox: new Set(), stack: new Set(), volume: new Set() };
    const engineCall = createEngineCall({ config, socketPath: engineSocket, known });
    const EID = "e".repeat(64);
    const filter = JSON.stringify({ label: [`com.mindstone.install=${INSTALL}`] });
    const allowed = [
      ["version", { method: "GET", path: `${API}/version` }],
      ["info", { method: "GET", path: `${API}/info` }],
      ["the image inspect", { method: "GET", path: `${API}/images/mindstone-agent-sandbox:latest/json` }],
      ["the container list", { method: "GET", path: `${API}/containers/json`, query: { all: "true", filters: filter } }],
      ["the network list", { method: "GET", path: `${API}/networks`, query: { filters: filter } }],
      ["the volume list", { method: "GET", path: `${API}/volumes`, query: { filters: filter } }],
    ];
    for (const [what, req] of allowed) {
      try { await engineCall(req); ok("GU19", `${what} is sent`); }
      catch (error) { fail("GU19", `${what} is sent`, error.message); }
    }
    known.sandbox.add(EID);
    const STACK = "d".repeat(64);
    known.stack.add(STACK);
    try { await engineCall({ method: "GET", path: `${API}/containers/${STACK}/json` }); ok("GU19", "the gateway's container is inspected"); }
    catch (error) { fail("GU19", "the gateway's container is inspected", error.message); }
    const refused = [
      ["a connect of a sandbox container", { method: "POST", path: `${API}/networks/${EID}/connect`, body: { Container: EID } }],
      ["a delete of the gateway's container", { method: "DELETE", path: `${API}/containers/${STACK}`, query: { force: "true" } }],
      ["a stop of the gateway's container", { method: "POST", path: `${API}/containers/${STACK}/stop`, query: { t: "5" } }],
      ["a network act on the gateway's id", { method: "DELETE", path: `${API}/networks/${STACK}` }],
      ["exec", { method: "POST", path: `${API}/containers/${EID}/exec`, body: { Cmd: ["sh"] } }],
      ["attach", { method: "POST", path: `${API}/containers/${EID}/attach` }],
      ["archive", { method: "GET", path: `${API}/containers/${EID}/archive`, query: { path: "/" } }],
      ["commit", { method: "POST", path: `${API}/commit`, query: { container: EID } }],
      ["update", { method: "POST", path: `${API}/containers/${EID}/update`, body: { Memory: 0 } }],
      ["build", { method: "POST", path: `${API}/build` }],
      ["pull", { method: "POST", path: `${API}/images/create`, query: { fromImage: "alpine" } }],
      ["the container list without all", { method: "GET", path: `${API}/containers/json`, query: { filters: filter } }],
      ["a filter in another encoding", { method: "GET", path: `${API}/containers/json`, query: { all: "true", filters: `label=com.mindstone.install=${INSTALL}` } }],
      ["a filter for another install", { method: "GET", path: `${API}/containers/json`, query: { all: "true", filters: JSON.stringify({ label: [`com.mindstone.install=${OTHER_INSTALL}`] }) } }],
      ["the role lookup with another role", { method: "GET", path: `${API}/containers/json`, query: { all: "true", filters: JSON.stringify({ label: [`com.mindstone.stack=${INSTALL}`, "com.mindstone.stack.role=console"] }) } }],
      ["another image", { method: "GET", path: `${API}/images/alpine:latest/json` }],
      ["an engine id the guard didn't create or list", { method: "POST", path: `${API}/containers/${"f".repeat(64)}/start` }],
      ["a connect of a container the guard didn't find", { method: "POST", path: `${API}/networks/${EID}/connect`, body: { Container: "c".repeat(64) } }],
      ["stop with a signal", { method: "POST", path: `${API}/containers/${EID}/stop`, query: { t: "5", signal: "SIGKILL" } }],
      ["delete with link", { method: "DELETE", path: `${API}/containers/${EID}`, query: { force: "true", link: "true" } }],
      ["a network create whose body isn't the checked one", { method: "POST", path: `${API}/networks/create`, body: buildNetworkBody(config, UA) }],
    ];
    for (const [what, req] of refused) {
      const before = stub.bytes;
      const count = stub.requests.length;
      try { await engineCall(req, req.path.endsWith("/networks/create") ? { ...buildNetworkBody(config, UA), Name: name(CA) } : undefined); fail("GU19", `${what} is refused with zero bytes written`, "sent"); }
      catch { check("GU19", `${what} is refused with zero bytes written`, stub.bytes === before && stub.requests.length === count); }
    }
    // A lint against a second path to the engine, not a proof. The guard's and the contract's imports are exactly
    // these, however spaced or commented, and counted; the guard names httpRequest twice (its import and the sink's one
    // call) and reaches process only by the members it needs. No dynamic import, require, fetch, built-in module lookup,
    // eval, Function, constructor access, escaped names, global object, Reflect or binding. String-built member access
    // is the residual; the guard runs with --disallow-code-generation-from-strings (S5).
    const source = readFileSync(join(ROOT, "sandbox/control/guard.mjs"), "utf8");
    const SPECIFIER = /\bfrom\s*(?:(?:\/\*[\s\S]*?\*\/|\/\/[^\n]*\n)\s*)*["']([^"']+)["']/g;
    const specifiers = [...source.matchAll(SPECIFIER)].map((m) => m[1]).sort();
    const httpNames = /import\s*\{([^}]*)\}\s*from\s*["']node:http["']/.exec(source)?.[1].replace(/\s+/g, " ").trim();
    const processOther = (source.match(/\bprocess\b/g) ?? []).length - (source.match(/\bprocess\s*\.\s*(?:env|argv|stdout|stderr|umask|getuid|exit)\b/g) ?? []).length;
    const contract = readFileSync(join(ROOT, "sandbox/control/contract.mjs"), "utf8");
    check("GU19", "the engine socket is opened in one place only",
      same(specifiers, ["./contract.mjs", "node:fs", "node:http", "node:url"])
      && (source.match(/\bimport\b(?!\s*\.\s*meta\b)/g) ?? []).length === 4
      && httpNames === "request as httpRequest, createServer"
      && (source.match(/\bhttpRequest\b/g) ?? []).length === 2
      && processOther === 2
      && !/\bimport\s*\(|\brequire\b|\bfetch\b|getBuiltinModule|\bbinding\b|_linkedBinding|dlopen|\beval\b|\bFunction\b|import\s*\*|\\u(?!0000)|\\x|\bglobalThis\b|\bglobal\b|\bReflect\b|\.\s*constructor\b|\[\s*["'`]constructor|getPrototypeOf|__proto__|\bWebSocket\b|\bWebAssembly\b|\bEventSource\b/.test(source)
      && same([...contract.matchAll(SPECIFIER)].map((m) => m[1]).sort(), ["node:crypto", "node:fs", "node:path", "node:url"])
      && (contract.match(/\bimport\b(?!\s*\.\s*meta\b)/g) ?? []).length === 4
      && !/\bimport\s*\(|\brequire\s*\(|\bfetch\b|getBuiltinModule|\beval\b|\bFunction\b|import\s*\*|\bprocess\b|\bglobalThis\b|\bglobal\b|\bReflect\b|\\u(?!0000)|\\x|\.\s*constructor\b|getPrototypeOf|\bWebSocket\b|\bWebAssembly\b/.test(contract),
      `${specifiers.join(",")} / ${httpNames} / process ${processOther}`);
    await stub.close();
  }

  // --- GU20: the ca- test vector. ---
  {
    const vectors = JSON.parse(readFileSync(join(ROOT, "sandbox/control/ca-test-vector.json"), "utf8")).vectors;
    for (const { configuredId, sandboxId } of vectors) check("GU20", `${configuredId} gives ${sandboxId}`, configuredAgentSandboxId(configuredId) === sandboxId);
    const { config } = loadGuardConfig({ ...baseEnv("/dev/null"), ...PROJECT_ENV });
    check("GU20", "the guard's project agent id for default is the vector's", config.projectAgentSandboxId === vectors.find((v) => v.configuredId === "default").sandboxId);
  }
} catch (error) {
  fail("GU", "the smoke ran to its end", error.stack);
} finally {
  rmSync(WORK, { recursive: true, force: true });
}

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the engine guard sends the engine only its templates, for this install, checked before every act (#396)");
