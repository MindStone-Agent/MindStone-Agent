// A stub engine guard on a Unix socket (#396): the guard's calls (sandbox/control/guard-rpc.schema.json) answered from
// an in-memory set of containers and networks, so the sandbox manager's smoke can see what the manager asks for, in
// which order. Every call is checked against the guard's schema (a call outside it is answered invalid_call and counted
// in `invalidCalls`), and every answer the stub gives is checked too (one outside it is counted in `invalidAnswers`).
// Knobs: a refusal at any call, a delay at any call (before or after its answer is made), an answer bent outside the schema, the guard not serving, egress's address on each network (normal,
// none, outside the subnet, or one address for every network), and objects the manager didn't make.
// Used by scripts/smoke-sandbox-manager.mjs. Not the guard: it checks nothing the manager should check itself. The
// manager against the real guard and a stub engine is S2b's run.
import { createServer } from "node:http";
import { randomBytes } from "node:crypto";
import { existsSync, unlinkSync } from "node:fs";
import { validateGuardAnswer, validateGuardCall } from "../sandbox/control/contract.mjs";
import { canonicalLimits } from "../sandbox/control/guard.mjs";

const hex64 = () => randomBytes(32).toString("hex");

export async function startStubGuard(socketPath, options = {}) {
  const knobs = {
    serving: true,
    imageId: `sha256:${"b".repeat(64)}`,
    // The project folder the host approved, as the guard's state gives it (contract version 3); "" for none
    projectId: "native-linux:2049:131074",
    installId: "0".repeat(32),
    project: "mindstone",
    // call name -> { error, detail } answered instead of the call (kept until cleared)
    refuse: new Map(),
    // call name -> milliseconds to wait before answering
    delay: new Map(),
    // call name -> milliseconds to wait after the answer is made and before it is sent (a list read, then slow to arrive)
    delayAfter: new Map(),
    // call name -> a function that bends the stub's answer before it is sent (a guard that answers outside its schema)
    bend: new Map(),
    // "normal": egress at .2 of the network's own 10.<n>.0.0/24; "none": no address; "outside": an address in
    // another subnet; "same": 10.200.0.2 on every network, in a subnet made to hold it
    egress: "normal",
    ...options,
  };
  const calls = [];
  let invalidCalls = 0;
  let invalidAnswers = 0;
  let maxRunning = 0;
  let subnets = 0;
  const containers = new Map(); // engineId -> { engineId, name, state, labels }
  const networks = new Map(); // engineId -> { engineId, name, labels, members, egressAddress?, networkSubnet? }
  // As the guard does (contract version 3): start starts only a container this stub just created and hasn't started.
  const unstarted = new Set();

  const labelsFor = (id) => ({ "com.mindstone.sandbox": "1", "com.mindstone.install": knobs.installId, "com.mindstone.sandbox.id": id });
  const nameFor = (id) => `${knobs.project}-sbx-${id}`;
  const byId = (map, id) => [...map.values()].filter((o) => o.labels["com.mindstone.sandbox.id"] === id);
  const running = () => [...containers.values()].filter((c) => c.state === "running").length;
  const egressFor = () => {
    subnets += 1;
    const n = subnets % 250;
    if (knobs.egress === "none") return {};
    if (knobs.egress === "outside") return { egressAddress: `10.${n}.1.2`, networkSubnet: `10.${n}.0.0/24` };
    if (knobs.egress === "same") return { egressAddress: "10.200.0.2", networkSubnet: "10.200.0.0/16" };
    return { egressAddress: `10.${n}.0.2`, networkSubnet: `10.${n}.0.0/24` };
  };

  const handlers = {
    createNetwork({ id }) {
      if (byId(networks, id).length > 0) return { ok: false, error: "engine_error", detail: "network exists" };
      const engineId = hex64();
      networks.set(engineId, { engineId, name: nameFor(id), labels: labelsFor(id), members: [], ...egressFor() });
      return { ok: true, networkId: engineId };
    },
    connect({ id }) {
      const [network] = byId(networks, id);
      if (!network) return { ok: false, error: "not_found", detail: `no network for ${id}` };
      if (network.members.length === 0) network.members.push(hex64(), hex64());
      const { egressAddress, networkSubnet } = network;
      return { ok: true, ...(egressAddress ? { egressAddress, networkSubnet } : {}) };
    },
    disconnect({ id }) {
      const [network] = byId(networks, id);
      if (!network) return { ok: false, error: "not_found", detail: `no network for ${id}` };
      network.members = [];
      return { ok: true };
    },
    createContainer({ id, spec }) {
      if (byId(containers, id).length > 0) return { ok: false, error: "engine_error", detail: "name in use" };
      const engineId = hex64();
      containers.set(engineId, {
        engineId, name: nameFor(id), state: "created",
        labels: { ...labelsFor(id), "com.mindstone.sandbox.token": spec.tokenSha256, "com.mindstone.sandbox.image": knobs.imageId, "com.mindstone.sandbox.limits": canonicalLimits(spec.limits), "com.mindstone.sandbox.project": spec.project ? knobs.projectId : "none" },
        spec,
      });
      unstarted.add(engineId);
      return { ok: true, containerId: engineId };
    },
    start({ id }) {
      const [container] = byId(containers, id);
      if (!container) return { ok: false, error: "not_found", detail: `no container for ${id}` };
      if (!unstarted.delete(container.engineId)) return { ok: false, error: "start_not_allowed", detail: "start starts only a container just created" };
      container.state = "running";
      maxRunning = Math.max(maxRunning, running());
      return { ok: true };
    },
    // As the guard does: the first container and the first network labeled for the id.
    remove({ id }) {
      const [container] = byId(containers, id);
      const [network] = byId(networks, id);
      if (container) containers.delete(container.engineId);
      if (network) networks.delete(network.engineId);
      return { ok: true, removed: Boolean(container || network) };
    },
    list() {
      return {
        ok: true,
        containers: [...containers.values()].map(({ engineId, name, state, labels }) => ({ engineId, name, state, labels })),
        networks: [...networks.values()].map(({ engineId, name, labels, members, egressAddress, networkSubnet }) => ({
          engineId, name, labels, members, ...(egressAddress ? { egressAddress, networkSubnet } : {}),
        })),
        volumes: [],
      };
    },
    removeOrphan() { return { ok: true, removed: false }; },
    state() { return knobs.serving ? { ok: true, serving: true, ...(knobs.imageId ? { imageId: knobs.imageId } : {}), ...(knobs.projectId ? { projectId: knobs.projectId } : {}) } : { ok: true, serving: false, reason: "the engine can't be used (stub)" }; },
  };

  async function handle(call) {
    calls.push(call);
    if (!validateGuardCall(call).valid) {
      invalidCalls += 1;
      return { ok: false, error: "invalid_call", detail: "the call isn't in the guard's schema" };
    }
    const wait = knobs.delay.get(call.call);
    if (wait) await new Promise((resolve) => setTimeout(resolve, wait));
    if (call.call !== "state" && !knobs.serving) return { ok: false, error: "engine_unsupported", detail: "the engine can't be used (stub)" };
    if (knobs.refuse.has(call.call)) return { ok: false, ...knobs.refuse.get(call.call) };
    const answer = handlers[call.call](call);
    const after = knobs.delayAfter.get(call.call);
    if (after) await new Promise((resolve) => setTimeout(resolve, after));
    return answer;
  }

  const server = createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", async () => {
      let call;
      try { call = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { call = undefined; }
      let answer = req.method === "POST" && req.url === "/v1/call" ? await handle(call) : { ok: false, error: "invalid_call", detail: "not the guard's route" };
      const bend = knobs.bend.get(call?.call);
      if (bend) answer = bend(answer);
      else if (!validateGuardAnswer(answer).valid) invalidAnswers += 1;
      res.writeHead(answer.ok ? 200 : 422, { "content-type": "application/json" });
      res.end(JSON.stringify(answer));
    });
  });
  if (existsSync(socketPath)) unlinkSync(socketPath);
  await new Promise((resolve) => server.listen(socketPath, resolve));

  return {
    knobs,
    calls,
    containers,
    networks,
    get invalidCalls() { return invalidCalls; },
    get invalidAnswers() { return invalidAnswers; },
    /** The most containers running at once since the last reset. */
    get maxRunning() { return maxRunning; },
    /** Calls of one kind (or all) since the last reset. */
    named: (name) => calls.filter((c) => c?.call === name),
    reset() { calls.length = 0; maxRunning = running(); },
    /** A container (and, unless told not to, its network) for an id, as another request or an older manager left it. */
    add(id, { state = "running", labels = {}, network = true } = {}) {
      const engineId = hex64();
      containers.set(engineId, { engineId, name: nameFor(id), state, labels: { ...labelsFor(id), ...labels } });
      let networkId;
      if (network) {
        networkId = hex64();
        networks.set(networkId, { engineId: networkId, name: nameFor(id), labels: labelsFor(id), members: [], ...egressFor() });
      }
      return { engineId, networkId };
    },
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}
