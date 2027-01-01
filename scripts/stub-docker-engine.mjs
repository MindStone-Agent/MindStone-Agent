// A stub container engine on a Unix socket (#396): the parts of Docker Engine API 1.47 the engine guard uses, with
// containers, networks and volumes kept in memory. It records every request (method, path, query, body) and counts
// every byte that reaches its socket, so a test can show a refused call reached it with zero bytes. Knobs let a test
// make it answer as an old engine, one without limits or seccomp, one that warns on create, one that lies on inspect,
// or one that ignores label filters. Where it matters to the guard it answers as Docker does: a network's inspect lists
// only running members, a container's inspect lists its own networks, a second connect is refused (403) and a
// disconnect of a non-member fails (500).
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
      OSType: "linux", MemoryLimit: true, PidsLimit: true, CpuCfsQuota: true, SwapLimit: true,
      SecurityOptions: ["name=seccomp,profile=builtin", "name=apparmor"],
    },
    image: "mindstone-agent-sandbox:latest",
    imageId: `sha256:${"a".repeat(64)}`,
    createWarnings: [],
    // engine id -> labels answered by inspect instead of the real ones (an engine that lies, or a swapped object)
    inspectLabels: new Map(),
    // list every object whatever the filter says (an engine that ignores filters, or a bug)
    ignoreFilters: false,
    // how a network's inspect reports its addresses: "normal" (one IPv4 subnet, members inside it), "ipv6only",
    // "twoIpv4" (two IPv4 subnets) or "outside" (egress's address outside the network's subnet)
    networkIpam: "normal",
    ...options,
  };
  const requests = [];
  let bytes = 0;
  let raw = 0;
  const containers = new Map(); // id -> { Id, name, State, Labels, body }
  const networks = new Map(); // id -> { Id, Name, Labels, members: Set, body }
  const volumes = new Map(); // name -> { Name, Labels }

  const matches = (labels, filters) => {
    if (!filters || knobs.ignoreFilters) return true;
    let parsed;
    try { parsed = JSON.parse(filters); } catch { return false; }
    return (parsed.label ?? []).every((pair) => {
      const at = pair.indexOf("=");
      return at > 0 && labels?.[pair.slice(0, at)] === pair.slice(at + 1);
    });
  };
  const labelsOf = (id, real) => (knobs.inspectLabels.has(id) ? knobs.inspectLabels.get(id) : real);
  let subnets = 0;
  const newNetwork = (Id, Name, Labels, body) => {
    subnets += 1;
    return { Id, Name, Labels, members: new Set(), connectedRunning: new Set(), addresses: new Map(), next: 2, subnet: `10.${subnets}.0.0/24`, body };
  };
  function networkInspect(n) {
    const running = [...n.members].filter((id) => containers.get(id)?.State === "running");
    const prefix = n.subnet.split(".").slice(0, 3).join(".");
    const config = knobs.networkIpam === "ipv6only" ? [{ Subnet: "fd00:10::/64" }]
      : knobs.networkIpam === "twoIpv4" ? [{ Subnet: n.subnet }, { Subnet: "10.250.0.0/24" }]
      : [{ Subnet: n.subnet }];
    const address = (id) => (knobs.networkIpam === "ipv6only" ? "" : knobs.networkIpam === "outside" ? `192.168.77.${n.addresses.get(id)}/24` : `${prefix}.${n.addresses.get(id)}/24`);
    return {
      Id: n.Id, Name: n.Name, Labels: labelsOf(n.Id, n.Labels), IPAM: { Driver: "default", Config: config },
      Containers: Object.fromEntries(running.map((id) => [id, { IPv4Address: address(id), IPv6Address: knobs.networkIpam === "ipv6only" ? `fd00:10::${n.addresses.get(id)}/64` : "" }])),
    };
  }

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
      if (!c) return [404, { message: "no such container" }];
      // A container connected while it was stopped shows the network by name, without its id, until it runs.
      const own = Object.fromEntries([...networks.values()].filter((n) => n.members.has(c.Id)).map((n) => [n.Name, { NetworkID: c.State === "running" || n.connectedRunning.has(c.Id) ? n.Id : "" }]));
      return [200, { Id: c.Id, Name: `/${c.name}`, State: { Status: c.State }, Config: { Labels: labelsOf(c.Id, c.Labels), Env: c.body?.Env ?? [] }, HostConfig: { Mounts: c.body?.HostConfig?.Mounts ?? null }, NetworkSettings: { Networks: own } }];
    }
    if (method === "GET" && p === "/networks") {
      return [200, [...networks.values()].filter((n) => matches(n.Labels, query.filters)).map((n) => ({ Id: n.Id, Name: n.Name, Labels: n.Labels, Containers: {} }))];
    }
    if (method === "GET" && (m = /^\/networks\/([0-9a-f]{64})$/.exec(p))) {
      const n = networks.get(m[1]);
      if (!n) return [404, { message: "no such network" }];
      return [200, networkInspect(n)];
    }
    if (method === "GET" && p === "/volumes") return [200, { Volumes: [...volumes.values()].filter((v) => matches(v.Labels, query.filters)) }];
    if (method === "GET" && (m = /^\/volumes\/([^/]+)$/.exec(p))) {
      const v = volumes.get(m[1]);
      return v ? [200, { ...v, Labels: labelsOf(`volume:${v.Name}`, v.Labels) }] : [404, { message: "no such volume" }];
    }
    if (method === "POST" && p === "/networks/create") {
      if ([...networks.values()].some((n) => n.Name === body.Name)) return [409, { message: "network exists" }];
      const Id = hex64();
      networks.set(Id, newNetwork(Id, body.Name, body.Labels ?? {}, body));
      return [201, { Id, Warning: "" }];
    }
    if (method === "POST" && (m = /^\/networks\/([0-9a-f]{64})\/(connect|disconnect)$/.exec(p))) {
      const n = networks.get(m[1]);
      if (!n) return [404, { message: "no such network" }];
      if (!containers.has(body.Container)) return [404, { message: "no such container" }];
      if (m[2] === "connect") {
        if (n.members.has(body.Container)) return [403, { message: "endpoint with name already exists in network" }];
        n.members.add(body.Container);
        n.addresses.set(body.Container, n.next++);
        if (containers.get(body.Container).State === "running") n.connectedRunning.add(body.Container);
      } else {
        if (!n.members.has(body.Container)) return [500, { message: "container is not connected to network" }];
        n.members.delete(body.Container);
        n.connectedRunning.delete(body.Container);
      }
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
  server.on("connection", (socket) => socket.on("data", (chunk) => { raw += chunk.length; }));
  if (existsSync(socketPath)) unlinkSync(socketPath);
  await new Promise((resolve) => server.listen(socketPath, resolve));

  return {
    knobs,
    requests,
    /** Body bytes received. */
    get bytes() { return bytes; },
    /** Every byte that reached the socket, headers included. */
    get raw() { return raw; },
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
      networks.set(Id, newNetwork(Id, Name, Labels));
      return Id;
    },
    addVolume(Name, Labels) { volumes.set(Name, { Name, Labels }); },
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}
