// A stub container engine on a Unix socket (#396): the parts of Docker Engine API 1.47 the engine guard uses, with
// containers, networks and volumes kept in memory. It records every request (method, path, query, body) and every
// byte it receives, so a test can show a refused call reached it with zero bytes. Knobs let a test make it answer as
// an old engine, one without limits or seccomp, one that warns on create, or one that lies on inspect.
// Used by scripts/smoke-sandbox-guard.mjs. Not a Docker: it checks nothing the guard should check itself.
import { createServer } from "node:http";
import { randomBytes } from "node:crypto";
import { existsSync, unlinkSync } from "node:fs";

const hex64 = () => randomBytes(32).toString("hex");

export async function startStubEngine(socketPath, options = {}) {
  const knobs = {
    versionStatus: 200,
    version: "27.3.1",
    info: {
      MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true,
      SecurityOptions: ["name=seccomp,profile=builtin", "name=apparmor"],
    },
    image: "mindstone-agent-sandbox:latest",
    imageId: `sha256:${"a".repeat(64)}`,
    createWarnings: [],
    // engine id -> labels answered by inspect instead of the real ones (an engine that lies, or a swapped object)
    inspectLabels: new Map(),
    ...options,
  };
  const requests = [];
  let bytes = 0;
  const containers = new Map(); // id -> { Id, name, State, Labels, body }
  const networks = new Map(); // id -> { Id, Name, Labels, members: Set, body }
  const volumes = new Map(); // name -> { Name, Labels }

  const matches = (labels, filters) => {
    if (!filters) return true;
    let parsed;
    try { parsed = JSON.parse(filters); } catch { return false; }
    return (parsed.label ?? []).every((pair) => {
      const at = pair.indexOf("=");
      return at > 0 && labels?.[pair.slice(0, at)] === pair.slice(at + 1);
    });
  };
  const labelsOf = (id, real) => (knobs.inspectLabels.has(id) ? knobs.inspectLabels.get(id) : real);

  function route(method, path, query, body) {
    const p = path.replace(/^\/v1\.47/, "");
    if (!path.startsWith("/v1.47/")) return [400, { message: "client version" }];
    let m;
    if (method === "GET" && p === "/version") return knobs.versionStatus === 200 ? [200, { Version: knobs.version, ApiVersion: "1.47", MinAPIVersion: "1.24" }] : [knobs.versionStatus, { message: "unsupported" }];
    if (method === "GET" && p === "/info") return [200, knobs.info];
    if (method === "GET" && (m = /^\/images\/(.+)\/json$/.exec(p))) return m[1] === knobs.image ? [200, { Id: knobs.imageId }] : [404, { message: "no such image" }];
    if (method === "GET" && p === "/containers/json") {
      const list = [...containers.values()].filter((c) => (query.all === "true" || c.State === "running") && matches(c.Labels, query.filters));
      return [200, list.map((c) => ({ Id: c.Id, Names: [`/${c.name}`], State: c.State, Labels: c.Labels }))];
    }
    if (method === "GET" && (m = /^\/containers\/([0-9a-f]{64})\/json$/.exec(p))) {
      const c = containers.get(m[1]);
      return c ? [200, { Id: c.Id, Name: `/${c.name}`, State: { Status: c.State }, Config: { Labels: labelsOf(c.Id, c.Labels) } }] : [404, { message: "no such container" }];
    }
    if (method === "GET" && p === "/networks") {
      return [200, [...networks.values()].filter((n) => matches(n.Labels, query.filters)).map((n) => ({ Id: n.Id, Name: n.Name, Labels: n.Labels, Containers: {} }))];
    }
    if (method === "GET" && (m = /^\/networks\/([0-9a-f]{64})$/.exec(p))) {
      const n = networks.get(m[1]);
      return n ? [200, { Id: n.Id, Name: n.Name, Labels: labelsOf(n.Id, n.Labels), Containers: Object.fromEntries([...n.members].map((id) => [id, {}])) }] : [404, { message: "no such network" }];
    }
    if (method === "GET" && p === "/volumes") return [200, { Volumes: [...volumes.values()].filter((v) => matches(v.Labels, query.filters)) }];
    if (method === "GET" && (m = /^\/volumes\/([^/]+)$/.exec(p))) {
      const v = volumes.get(m[1]);
      return v ? [200, { ...v, Labels: labelsOf(`volume:${v.Name}`, v.Labels) }] : [404, { message: "no such volume" }];
    }
    if (method === "POST" && p === "/networks/create") {
      if ([...networks.values()].some((n) => n.Name === body.Name)) return [409, { message: "network exists" }];
      const Id = hex64();
      networks.set(Id, { Id, Name: body.Name, Labels: body.Labels ?? {}, members: new Set(), body });
      return [201, { Id, Warning: "" }];
    }
    if (method === "POST" && (m = /^\/networks\/([0-9a-f]{64})\/(connect|disconnect)$/.exec(p))) {
      const n = networks.get(m[1]);
      if (!n) return [404, { message: "no such network" }];
      if (!containers.has(body.Container)) return [404, { message: "no such container" }];
      if (m[2] === "connect") n.members.add(body.Container); else n.members.delete(body.Container);
      return [200, {}];
    }
    if (method === "POST" && p === "/containers/create") {
      if ([...containers.values()].some((c) => c.name === query.name)) return [409, { message: "name in use" }];
      const Id = hex64();
      containers.set(Id, { Id, name: query.name, State: "created", Labels: body.Labels ?? {}, body });
      return [201, { Id, Warnings: knobs.createWarnings }];
    }
    if (method === "POST" && (m = /^\/containers\/([0-9a-f]{64})\/(start|stop)$/.exec(p))) {
      const c = containers.get(m[1]);
      if (!c) return [404, { message: "no such container" }];
      if (m[2] === "start") { if (c.State === "running") return [304, undefined]; c.State = "running"; }
      else { if (c.State !== "running") return [304, undefined]; c.State = "exited"; }
      return [204, undefined];
    }
    if (method === "DELETE" && (m = /^\/containers\/([0-9a-f]{64})$/.exec(p))) {
      if (!containers.delete(m[1])) return [404, { message: "no such container" }];
      for (const n of networks.values()) n.members.delete(m[1]);
      return [204, undefined];
    }
    if (method === "DELETE" && (m = /^\/networks\/([0-9a-f]{64})$/.exec(p))) {
      const n = networks.get(m[1]);
      if (!n) return [404, { message: "no such network" }];
      if (n.members.size > 0) return [403, { message: "network has active endpoints" }];
      networks.delete(m[1]);
      return [204, undefined];
    }
    if (method === "DELETE" && (m = /^\/volumes\/([^/]+)$/.exec(p))) return volumes.delete(m[1]) ? [204, undefined] : [404, { message: "no such volume" }];
    return [404, { message: `page not found: ${method} ${p}` }];
  }

  const server = createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => { bytes += chunk.length; chunks.push(chunk); });
    req.on("end", () => {
      const url = new URL(req.url ?? "/", "http://docker");
      const query = Object.fromEntries(url.searchParams.entries());
      const raw = Buffer.concat(chunks).toString("utf8");
      let body;
      try { body = raw === "" ? undefined : JSON.parse(raw); } catch { body = undefined; }
      requests.push({ method: req.method, path: url.pathname, query, body });
      const [status, answer] = route(req.method, url.pathname, query, body ?? {});
      res.writeHead(status, answer === undefined ? {} : { "content-type": "application/json" });
      res.end(answer === undefined ? undefined : JSON.stringify(answer));
    });
  });
  server.on("connection", (socket) => socket.on("data", () => {}));
  if (existsSync(socketPath)) unlinkSync(socketPath);
  await new Promise((resolve) => server.listen(socketPath, resolve));

  return {
    knobs,
    requests,
    get bytes() { return bytes; },
    containers,
    networks,
    volumes,
    /** A container the guard didn't make (the gateway, egress, another install's sandbox). */
    addContainer(name, Labels, State = "running") {
      const Id = hex64();
      containers.set(Id, { Id, name, State, Labels });
      return Id;
    },
    addNetwork(Name, Labels) {
      const Id = hex64();
      networks.set(Id, { Id, Name, Labels, members: new Set() });
      return Id;
    },
    addVolume(Name, Labels) { volumes.set(Name, { Name, Labels }); },
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}
