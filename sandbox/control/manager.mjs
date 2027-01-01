// The sandbox manager (#396): the gateway asks it for a sandbox per agent, and it asks the engine guard
// (sandbox/control/guard.mjs) for the containers and networks, over the guard's Unix socket. It holds no engine
// socket and runs no program: it is the only process in its container (design section 8.3; plan v2.2, G3 and G8).
//
// One route: POST /v1/sandbox with `Authorization: Bearer <manager token>` and one request of four actions (ensure,
// stop, remove, retain). Anything else is refused before the manager asks the guard anything.
//
// Rules (each with a row in scripts/smoke-sandbox-manager.mjs, and a mutant in scripts/smoke-sandbox-manager-mutation.sh):
//   R8   only the one route, method, token and body; every key exact for its action
//   R9   only a ua- id (at most 40 characters) or a ca- id, before any guard call
//   R10, R29  the project folder only for the configured agent the host approved, and only when it did
//   R11  limits within the host's ceilings, and the in-memory folders within the memory rule; refused, never capped
//   R16  a running sandbox is kept only with the same token hash, image and limits; anything else is removed and
//        created again, never restarted
//   R17 (the manager's half)  the egress proxy's network map gets an address only when it is inside the network's
//        subnet and no other sandbox has it; an address already mapped is refused, never overwritten
// Every action on one id runs in that id's queue, in order. A failed create removes what this request made, and only
// when every object for the id is one whose engine id this request got back. Capacity, leases, idle stop, `retain`
// and the start-time rebuild of the network map are S2b's: here `retain` is validated and answered 501, and an
// `ensure` at the cap answers all_busy without evicting anything.
// One JSON line per request on stdout: action, id, outcome, reason, ms. Never a token, a credential or a hash.

import { createServer, request as httpRequest } from "node:http";
import { createHash, timingSafeEqual } from "node:crypto";
import { readFile, rename, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { configuredAgentSandboxId, validateGuardAnswer, validateGuardCall } from "./contract.mjs";
import { IPV4, IPV4_CIDR, canonicalLimits, inSubnet, sizeMb } from "./guard.mjs";

export const ROUTE = "/v1/sandbox";
export const BODY_MAX_BYTES = 8192;
export const RETAIN_MAX_BYTES = 65536;
const TMP_MB = 512;
const SHM_MB = 64;
const EXEC_SERVER_MB = 256;
const TIMEOUT_CEILING = 1800;
const UA_ID = /^ua-[a-z0-9]+$/;
const CA_ID = /^ca-[0-9a-f]{20}$/;
const ID_MAX = 40;
const LIMIT_KEYS = ["memoryMb", "cpus", "pids", "workspaceMb", "commandTimeoutSeconds"];
const KEYS = {
  ensure: ["action", "id", "limits", "tokenSha256", "egressCredential", "project", "maxRunning", "generation"],
  stop: ["action", "id"],
  remove: ["action", "id"],
  retain: ["action", "generation", "ids", "leased"],
};
const RETAIN_IDS_MAX = 500;

export class ManagerError extends Error {
  constructor(status, code, detail) {
    super(detail ?? code);
    this.status = status;
    this.code = code;
  }
}
const invalid = (detail) => new ManagerError(400, "invalid_request", detail);

// --- Configuration: the manager's own environment, written by the installer. The gateway can't set any of it. ---

export function loadManagerConfig(env = process.env) {
  const problems = [];
  const config = {
    port: Number(env.MINDSTONE_MANAGER_PORT ?? "8091"),
    host: env.MINDSTONE_MANAGER_HOST || "0.0.0.0",
    tokenFile: env.MINDSTONE_MANAGER_TOKEN_FILE || "/run/mindstone-manager/token",
    guardSocket: env.MINDSTONE_GUARD_SOCKET || "/run/mindstone-guard/guard.sock",
    networkMap: env.MINDSTONE_EGRESS_NETWORK_MAP || "/run/mindstone-egress-map/networks.json",
    ceilings: {
      memoryMb: sizeMb(env.MINDSTONE_SANDBOX_MEMORY ?? "2g"),
      cpus: Math.floor(Number(env.MINDSTONE_SANDBOX_CPUS ?? "2")),
      pids: Number(env.MINDSTONE_SANDBOX_PIDS ?? "512"),
      workspaceMb: sizeMb(env.MINDSTONE_SANDBOX_WORKSPACE_SIZE ?? "1g"),
      commandTimeoutSeconds: TIMEOUT_CEILING,
    },
    scratchMb: sizeMb(env.MINDSTONE_SANDBOX_SCRATCH_SIZE ?? "1g"),
    maxRunning: Number(env.MINDSTONE_SANDBOX_MAX_RUNNING ?? "16"),
    // The host approved a project folder for this one configured agent (the installer writes MINDSTONE_PROJECT_AGENT
    // only with a project). The manager never learns the path: only that the approval exists, and for which agent.
    projectAgentSandboxId: env.MINDSTONE_PROJECT_AGENT ? configuredAgentSandboxId(env.MINDSTONE_PROJECT_AGENT) : "",
  };
  if (!Number.isInteger(config.port) || config.port < 1 || config.port > 65535) problems.push("MINDSTONE_MANAGER_PORT");
  for (const [name, value] of Object.entries(config.ceilings)) if (!Number.isInteger(value) || value < 1) problems.push(`ceiling ${name}`);
  if (!Number.isInteger(config.scratchMb) || config.scratchMb < 1) problems.push("MINDSTONE_SANDBOX_SCRATCH_SIZE");
  if (!Number.isInteger(config.maxRunning) || config.maxRunning < 1) problems.push("MINDSTONE_SANDBOX_MAX_RUNNING");
  return { config, problems };
}

// --- The request: R8, R9, R10, R11. Every check runs before the guard is asked anything. ---

const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const exactKeys = (value, keys, what) => {
  const have = Object.keys(value);
  const extra = have.filter((key) => !keys.includes(key));
  const missing = keys.filter((key) => !Object.hasOwn(value, key));
  if (extra.length > 0) throw invalid(`${what}: unknown key ${JSON.stringify(extra[0]).slice(0, 80)}`);
  if (missing.length > 0) throw invalid(`${what}: missing ${missing[0]}`);
};

/** R9: a User agent's id as it is, or a configured agent's ca- id. Anything else is refused. */
export function checkId(id) {
  if (typeof id !== "string") throw new ManagerError(400, "invalid_id", "the id isn't a string");
  if (!(UA_ID.test(id) && id.length <= ID_MAX) && !CA_ID.test(id)) throw new ManagerError(400, "invalid_id", "the id is neither a User agent's nor a configured agent's");
  return id;
}

/** The memory rule: every in-memory folder plus the exec server's share fits in the memory limit. */
export function memoryRuleProblem(limits, project, scratchMb) {
  const tmpfsMb = limits.workspaceMb + TMP_MB + SHM_MB + (project ? scratchMb : 0);
  return tmpfsMb + EXEC_SERVER_MB > limits.memoryMb ? `the in-memory folders (${tmpfsMb} MB) and the exec server (${EXEC_SERVER_MB} MB) don't fit in ${limits.memoryMb} MB` : "";
}

/** The request, parsed and checked, or a ManagerError. */
export function checkRequest(config, body) {
  if (!isObject(body)) throw invalid("the body isn't one JSON object");
  const action = body.action;
  if (typeof action !== "string" || !Object.hasOwn(KEYS, action)) throw invalid("unknown action");
  exactKeys(body, KEYS[action], action);
  if (action === "retain") {
    if (!Number.isSafeInteger(body.generation) || body.generation < 0) throw invalid("retain: generation isn't a whole number");
    for (const key of ["ids", "leased"]) {
      if (!Array.isArray(body[key]) || body[key].length > RETAIN_IDS_MAX) throw invalid(`retain: ${key} isn't a list of at most ${RETAIN_IDS_MAX}`);
      body[key].forEach(checkId);
    }
    const ids = new Set(body.ids);
    if (!body.leased.every((id) => ids.has(id))) throw invalid("retain: leased isn't a subset of ids");
    return { action, generation: body.generation, ids: body.ids, leased: body.leased };
  }
  const id = checkId(body.id);
  if (action !== "ensure") return { action, id };
  if (!isObject(body.limits)) throw invalid("ensure: limits isn't an object");
  exactKeys(body.limits, LIMIT_KEYS, "ensure limits");
  if (typeof body.project !== "boolean") throw invalid("ensure: project isn't true or false");
  if (!Number.isSafeInteger(body.maxRunning) || body.maxRunning < 1) throw invalid("ensure: maxRunning isn't a whole number of 1 or more");
  if (!Number.isSafeInteger(body.generation) || body.generation < 0) throw invalid("ensure: generation isn't a whole number");
  const spec = { limits: body.limits, tokenSha256: body.tokenSha256, egressCredential: body.egressCredential, project: body.project };
  // The call the guard will get, checked against the guard's own schema before anything is sent.
  if (!validateGuardCall({ call: "createContainer", id, spec }).valid) throw invalid("ensure: the limits, token hash or credential aren't of the guard's forms");
  // R11: refused above a ceiling, never capped, so a mismatch is visible.
  for (const [name, ceiling] of Object.entries(config.ceilings)) {
    if (spec.limits[name] > ceiling) throw new ManagerError(422, "over_ceiling", `${name} ${spec.limits[name]} is over the host's ceiling ${ceiling}`);
  }
  const problem = memoryRuleProblem(spec.limits, spec.project, config.scratchMb);
  if (problem) throw new ManagerError(422, "limits_inconsistent", problem);
  // R10, R29: the project folder only for the agent the host approved, and only when it did.
  if (spec.project && (config.projectAgentSandboxId === "" || id !== config.projectAgentSandboxId)) {
    throw new ManagerError(422, "project_not_allowed", "the project folder is mounted only for the agent the host approved");
  }
  return { action, id, spec, maxRunning: body.maxRunning, generation: body.generation };
}

// --- The guard, over its Unix socket. Every call and every answer is checked against the guard's schema. ---

export function createGuardClient(socketPath) {
  return function guardCall(call) {
    if (!validateGuardCall(call).valid) return Promise.reject(new ManagerError(500, "guard_error", `the manager built a ${call?.call} call outside the guard's schema`));
    const payload = JSON.stringify(call);
    return new Promise((resolve, reject) => {
      const req = httpRequest({ socketPath, method: "POST", path: "/v1/call", headers: { "content-type": "application/json", "content-length": Buffer.byteLength(payload) } }, (res) => {
        const chunks = [];
        res.on("data", (chunk) => chunks.push(chunk));
        res.on("end", () => {
          let answer;
          try { answer = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { reject(new ManagerError(502, "guard_error", "the guard's answer isn't JSON")); return; }
          if (!validateGuardAnswer(answer).valid) { reject(new ManagerError(502, "guard_error", "the guard's answer isn't of its schema")); return; }
          resolve(answer);
        });
        res.on("error", reject);
      });
      req.on("error", (error) => reject(new ManagerError(503, "guard_unreachable", `the guard can't be reached (${error.code ?? error.message})`)));
      req.end(payload);
    });
  };
}

// A guard refusal, as the manager answers it.
const GUARD_STATUS = { over_ceiling: 422, limits_inconsistent: 422, project_not_allowed: 422, engine_unsupported: 503, limits_not_enforced: 503, stack_not_running: 503 };
function guardRefusal(call, answer) {
  const code = answer.error === "limits_not_enforced" ? "engine_unsupported" : answer.error;
  const status = GUARD_STATUS[answer.error] ?? 502;
  return new ManagerError(status, status === 502 ? "guard_error" : code, `the guard refused ${call}: ${answer.error}${answer.detail ? ` (${answer.detail})` : ""}`.slice(0, 512));
}

// --- The manager. ---

export function createManager({ config, guardCall = createGuardClient(config.guardSocket) }) {
  // Every action on one id runs in that id's queue, in order (2.3.3 step 0).
  const queues = new Map();
  function inQueue(id, task) {
    const before = queues.get(id) ?? Promise.resolve();
    const run = before.then(task, task);
    const tail = run.then(() => undefined, () => undefined);
    queues.set(id, tail);
    tail.then(() => { if (queues.get(id) === tail) queues.delete(id); });
    return run;
  }
  // One capacity decision at a time, across ids; a request that passes counts itself until its create is done.
  let capacity = Promise.resolve();
  const starting = new Set();
  const created = new Map(); // id -> { generation }: the generation its ensure carried (S2b's retain reads it)
  // The egress proxy's network map: the proxy's address on each sandbox network -> that sandbox's id.
  const networkMap = new Map();

  async function guard(call) {
    const answer = await guardCall(call);
    if (!answer.ok) throw guardRefusal(call.call, answer);
    return answer;
  }

  async function writeNetworkMap() {
    const sorted = Object.fromEntries([...networkMap.entries()].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
    const temporary = join(dirname(config.networkMap), `.networks.json.${process.pid}.tmp`);
    await writeFile(temporary, `${JSON.stringify(sorted)}\n`, { mode: 0o644 });
    await rename(temporary, config.networkMap);
  }

  /** Drops every entry for the id, and writes the map before the removal answers. */
  async function unmap(id) {
    let changed = false;
    for (const [address, owner] of networkMap) if (owner === id) { networkMap.delete(address); changed = true; }
    if (changed) await writeNetworkMap();
  }

  /** R17's manager half: map the proxy's address on the id's network to the id, or say why it isn't. */
  async function publish(id, network) {
    const address = network?.egressAddress;
    const subnet = network?.networkSubnet;
    if (address === undefined || subnet === undefined) return "the guard gave no egress address for this sandbox's network";
    if (!IPV4.test(address) || !IPV4_CIDR.test(subnet) || !inSubnet(address, subnet)) return `egress's address ${String(address).slice(0, 40)} isn't inside the network's subnet`;
    const owner = networkMap.get(address);
    if (owner !== undefined && owner !== id) return `egress's address ${address} is already mapped to another sandbox; the map wasn't changed`;
    for (const [other, holder] of networkMap) if (holder === id && other !== address) networkMap.delete(other);
    networkMap.set(address, id);
    try {
      await writeNetworkMap();
    } catch (error) {
      networkMap.delete(address);
      return `the network map can't be written (${error.code ?? error.message})`;
    }
    return "";
  }

  const mine = (id) => (object) => object.labels?.["com.mindstone.sandbox.id"] === id;

  async function removeSandbox(id) {
    const answer = await guard({ call: "remove", id });
    await unmap(id);
    created.delete(id);
    return answer.removed === true;
  }

  /** Removes what this request made, in reverse, only when every object for the id is one this request got back. */
  async function rollBack(id, made) {
    let listed;
    try { listed = await guard({ call: "list" }); } catch { return "the guard's list failed, so nothing was removed"; }
    const objects = [...listed.containers.filter(mine(id)), ...listed.networks.filter(mine(id))];
    if (objects.length === 0) return "";
    const foreign = objects.find((object) => !made.has(object.engineId));
    if (foreign) return `an object for ${id} that this request didn't make is there (${foreign.name}); nothing was removed`;
    try { await removeSandbox(id); } catch (error) { return `the removal failed (${error.message})`; }
    return "";
  }

  async function ensure(request) {
    const { id, spec, maxRunning, generation } = request;
    const state = await guard({ call: "state" });
    if (state.serving !== true || typeof state.imageId !== "string") throw new ManagerError(503, "engine_unsupported", `the guard doesn't serve${state.reason ? ` (${state.reason})` : ""}`.slice(0, 512));
    const listed = await guard({ call: "list" });
    const containers = listed.containers.filter(mine(id));
    const networks = listed.networks.filter(mine(id));
    const [container] = containers;
    // R16: kept only running, alone, with the same token hash, image and limits.
    const current = containers.length === 1 && networks.length === 1 && container.state === "running"
      && container.labels["com.mindstone.sandbox.token"] === spec.tokenSha256
      && container.labels["com.mindstone.sandbox.image"] === state.imageId
      && container.labels["com.mindstone.sandbox.limits"] === canonicalLimits(spec.limits);
    if (current) {
      // Mapped already, or mapped now from the guard's list (after a manager restart, say).
      const unmapped = [...networkMap.values()].includes(id) ? "" : await publish(id, networks[0]);
      return { id, started: false, unmapped };
    }
    // Anything else that exists is removed first, then created anew: a stopped container is never restarted.
    if (containers.length > 0 || networks.length > 0) await removeSandbox(id);

    // Capacity (S2a): at min(maxRunning, ceiling) the request answers all_busy. Eviction and leases are S2b's.
    const cap = Math.min(maxRunning, config.maxRunning);
    const gate = capacity;
    let release;
    capacity = new Promise((resolve) => { release = resolve; });
    try {
      await gate;
      const now = await guard({ call: "list" });
      const running = new Set(now.containers.filter((c) => c.state === "running").map((c) => c.labels["com.mindstone.sandbox.id"]));
      for (const other of starting) running.add(other);
      running.delete(id);
      if (running.size >= cap) throw new ManagerError(409, "all_busy", `every sandbox on this install is busy (${running.size} running, the most allowed is ${cap})`);
      starting.add(id);
    } finally {
      release();
    }

    const made = new Set();
    try {
      const network = await guard({ call: "createNetwork", id });
      made.add(network.networkId);
      const connected = await guard({ call: "connect", id });
      const box = await guard({ call: "createContainer", id, spec });
      made.add(box.containerId);
      await guard({ call: "start", id });
      created.set(id, { generation });
      const unmapped = await publish(id, connected);
      return { id, started: true, unmapped };
    } catch (error) {
      const left = await rollBack(id, made);
      if (left) error.message = `${error.message}; ${left}`.slice(0, 512);
      throw error;
    } finally {
      starting.delete(id);
    }
  }

  /** One checked request, in its id's queue. Resolves to [status, answer]. */
  async function act(request) {
    if (request.action === "retain") throw new ManagerError(501, "not_implemented", "retain is the next slice's (S2b)");
    return inQueue(request.id, async () => {
      if (request.action === "ensure") {
        const result = await ensure(request);
        return [200, { ok: true, id: result.id, address: `sbx-${result.id}`, started: result.started, egress: result.unmapped === "", ...(result.unmapped ? { egressReason: result.unmapped } : {}) }];
      }
      const removed = await removeSandbox(request.id);
      return [200, request.action === "stop" ? { ok: true, stopped: removed } : { ok: true, removed }];
    });
  }

  return { act, networkMap, created, queues };
}

// --- The server: one route, the token by hash, the body's size before it is read whole. ---

const digest = (value) => createHash("sha256").update(value).digest();

async function tokenOk(config, header) {
  let token;
  try { token = (await readFile(config.tokenFile, "utf8")).trim(); } catch { return false; }
  if (token.length < 32) return false;
  const given = String(header ?? "").startsWith("Bearer ") ? String(header).slice(7).trim() : "";
  return timingSafeEqual(digest(given), digest(token));
}

export function serveManager(manager, config, { log = (line) => process.stdout.write(`${line}\n`) } = {}) {
  const server = createServer((req, res) => {
    const started = Date.now();
    let action = "?";
    let id = null;
    const send = (status, answer) => {
      if (res.headersSent) return;
      res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
      res.end(JSON.stringify(answer));
      log(JSON.stringify({ manager: action, id, outcome: answer.ok ? "ok" : answer.error, ...(answer.ok ? {} : { reason: String(answer.detail ?? "").slice(0, 200) }), ms: Date.now() - started }));
    };
    const refuse = (status, error, detail) => { req.resume(); send(status, { ok: false, error, ...(detail ? { detail } : {}) }); };
    const url = new URL(req.url ?? "/", "http://manager");
    if (url.pathname !== ROUTE || url.search !== "") return refuse(404, "not_found");
    if (req.method !== "POST") return refuse(405, "method_not_allowed");
    tokenOk(config, req.headers.authorization).then((ok) => {
      if (!ok) return refuse(401, "unauthorized");
      const chunks = [];
      let size = 0;
      let over = false;
      req.on("data", (chunk) => {
        size += chunk.length;
        if (over) return;
        if (size > RETAIN_MAX_BYTES) {
          over = true;
          chunks.length = 0;
          res.on("finish", () => req.destroy());
          send(413, { ok: false, error: "too_large", detail: `a request is at most ${BODY_MAX_BYTES} bytes, ${RETAIN_MAX_BYTES} for retain` });
          return;
        }
        chunks.push(chunk);
      });
      req.on("end", async () => {
        if (over) return;
        let body;
        try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { return send(400, { ok: false, error: "invalid_request", detail: "the body isn't JSON" }); }
        action = typeof body?.action === "string" ? body.action.slice(0, 16) : "?";
        id = typeof body?.id === "string" && body.id.length <= ID_MAX ? body.id : null;
        if (size > BODY_MAX_BYTES && body?.action !== "retain") return send(413, { ok: false, error: "too_large", detail: `a request other than retain is at most ${BODY_MAX_BYTES} bytes` });
        try {
          const request = checkRequest(config, body);
          const [status, answer] = await manager.act(request);
          send(status, answer);
        } catch (error) {
          const status = error instanceof ManagerError ? error.status : 500;
          send(status, { ok: false, error: error instanceof ManagerError ? error.code : "internal", detail: String(error.message ?? "").slice(0, 512) });
        }
      });
    }, () => refuse(401, "unauthorized"));
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(config.port, config.host, () => resolve(server));
  });
}

async function main() {
  const { config, problems } = loadManagerConfig();
  if (problems.length > 0) throw new Error(`the manager's environment is incomplete: ${problems.join(", ")}`);
  if (typeof process.getuid === "function" && process.getuid() === 0) throw new Error("the manager doesn't run as root");
  const manager = createManager({ config });
  await serveManager(manager, config);
  process.stdout.write(`${JSON.stringify({ manager: "started", port: config.port })}\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((error) => { process.stderr.write(`sandbox-manager: ${error.message}\n`); process.exit(1); });
}
