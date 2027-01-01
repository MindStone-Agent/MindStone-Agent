// The per-agent stack's compose rules (#396; plan v2.2 2.20's G1, G7's socket rule and G9, as 2.24 C2 rules G11), in one
// module. install-stack.sh's G11 check runs it in the gateway image just built, on every per-agent run, with the stack's
// resolved config on stdin (every file the installer uses, every profile on, as `docker compose config --format json
// --no-env-resolution` prints it); scripts/smoke-agent-sandbox-compose.mjs imports the same rules, so there is one copy.
// No engine, no network, no files: it reads stdin only when run as a script, and nothing when imported.
//
//   node scripts/agent-sandbox-compose-rules.mjs < config.json
//
// prints "G11_OK" and exits 0; or one "G11_REFUSED <rule>: <problem>" line per problem (each names the service) and
// exits 1; or "G11_UNREADABLE <why>" and exits 2 when stdin isn't a compose config.
import { posix } from "node:path";
import { pathToFileURL } from "node:url";

export const GUARD = "sandbox-guard";
export const MANAGER = "sandbox-manager";

export const show = (v) => JSON.stringify(v);
export const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
export const sorted = (a) => [...a].sort();
export const names = (x) => (x == null ? [] : Array.isArray(x) ? x.map(String) : Object.keys(x));
export const services = (c) => Object.entries(c.services ?? {});
export const mounts = (s) => s?.volumes ?? [];
export const guardVolumeName = (c) => `${c.name}_guard-socket`;
// A mount reaches the guard's socket folder when it names the guard-socket volume, or any volume that resolves to the
// same engine volume (its name: is <project>_guard-socket).
export const isGuardSocket = (c, m) => m?.type === "volume" && typeof m.source === "string" && (m.source === "guard-socket" || c.volumes?.[m.source]?.name === guardVolumeName(c));
// S2-2: what reaches the engine is decided by containment, not by path text (smoke-sandbox.sh's socket rows use the
// same rule). A host path reaches the engine when it equals, contains or is inside one of the engine's paths: its
// sockets, its data and state folders, containerd's (whose socket is as much root on the host), and the guard's own socket source (MINDSTONE_DOCKER_SOCKET, when the installer
// names another). `/` contains all of them, and a rootless engine's data (~/.local/share/docker) counts wherever it is.
// A mount's host paths are a bind's source and, for a volume, its device when the volume is a local bind
// (driver_opts o=bind). So /var/run, /run, / and a volume bound to /run are caught, not only a path spelling docker.sock.
export const ENGINE_PATHS = ["/var/run/docker.sock", "/run/docker.sock", "/var/lib/docker", "/run/docker", "/var/run/docker", "/run/containerd", "/var/run/containerd", "/var/lib/containerd"];
export const SOCKET_TARGET = "/var/run/docker.sock";
export const normPath = (p) => posix.normalize(String(p)).replace(/(.)\/+$/, "$1");
export const within = (outer, inner) => outer === "/" || inner === outer || inner.startsWith(`${outer}/`);
export const guardSocketSource = (c) => mounts(c.services?.[GUARD]).find((m) => m.type === "bind" && m.target === SOCKET_TARGET)?.source;
export const enginePaths = (c) => [...ENGINE_PATHS, guardSocketSource(c)].filter((p) => typeof p === "string" && p.startsWith("/")).map(normPath);
export const reachesEnginePath = (c, p) => {
  if (typeof p !== "string" || !p.startsWith("/")) return false;
  const h = normPath(p);
  return h === "/" || /(^|\/)\.local\/share\/docker(\/|$)/.test(h) || enginePaths(c).some((e) => within(h, e) || within(e, h));
};
export const bindDevice = (v) => (String(v?.driver_opts?.o ?? "").split(",").some((o) => ["bind", "rbind"].includes(o.trim())) ? v.driver_opts.device : undefined);
export const hostPaths = (c, m) => (m?.type === "bind" ? [m.source] : m?.type === "volume" ? [bindDevice(c.volumes?.[m.source])] : []).filter((p) => typeof p === "string");
export const reachesEngine = (c, m) => hostPaths(c, m).some((p) => reachesEnginePath(c, p));
export const holders = (c, test) => sorted(services(c).filter(([, s]) => mounts(s).some(test)).map(([n]) => n));
export const guardSocketMounts = (c, name) => mounts(c.services?.[name]).filter((m) => isGuardSocket(c, m));

// G1: the set of services that mount the volume is exactly the guard and the manager, over every service.
export function checkG1(c) {
  const h = holders(c, (m) => isGuardSocket(c, m));
  return same(h, [GUARD, MANAGER]) ? [] : [`mounted by ${show(h)}`];
}

// G7's socket rule: the set of services with a mount that reaches the engine is exactly the guard.
export function checkDockerSocket(c) {
  const h = holders(c, (m) => reachesEngine(c, m));
  return same(h, [GUARD]) ? [] : [`mounted by ${show(h)}`];
}

// G9: nothing reaches the guard's or the manager's namespaces, the host's, or the engine another way. The one mount
// that may reach the engine is the guard's own socket bind (G7 pins it: the only holder, exactly that bind); every other
// mount of every service, and every volume, is checked by containment (S2-2).
export function checkG9(c) {
  const bad = [];
  const at = guardVolumeName(c);
  for (const [name, s] of services(c)) {
    if (s.volumes_from?.length) bad.push(`${name} has volumes_from ${show(s.volumes_from)}`);
    for (const key of ["pid", "ipc", "network_mode"]) {
      const v = String(s[key] ?? "");
      if (/^(service|container):/.test(v)) bad.push(`${name} has ${key}: ${v}`);
    }
    for (const key of ["pid", "ipc", "network_mode", "uts", "userns_mode", "cgroup"]) if (s[key] === "host") bad.push(`${name} has ${key}: host`);
    if (s.privileged) bad.push(`${name} is privileged`);
    if (s.devices?.length) bad.push(`${name} has devices ${show(s.devices)}`);
    if (s.cap_add?.length) bad.push(`${name} has cap_add ${show(s.cap_add)}`);
    for (const m of mounts(s)) {
      if (name === GUARD && m.type === "bind" && m.target === SOCKET_TARGET) continue;
      for (const p of hostPaths(c, m)) {
        if (reachesEnginePath(c, p)) bad.push(m.type === "bind" ? `${name} binds ${p}` : `${name} mounts volume ${m.source}, a bind of ${p}`);
      }
    }
  }
  for (const [key, v] of Object.entries(c.volumes ?? {})) {
    if (key !== "guard-socket" && v?.name === at) bad.push(`volume ${key} is named ${at}`);
    const device = bindDevice(v);
    if (typeof device === "string" && reachesEnginePath(c, device)) bad.push(`volume ${key} binds ${device}`);
  }
  const own = c.volumes?.["guard-socket"];
  if (!own || own.name !== at || own.external) bad.push(`guard-socket itself is ${show(own)}, not the stack's own ${at}`);
  return bad;
}

// G11: every rule above, as "<rule>: <problem>" lines (each problem names its service or volume); none when the config
// keeps them all. A config without the guard or the manager isn't the per-agent stack at all.
export function checkG11(c) {
  const missing = [GUARD, MANAGER].filter((s) => !c.services?.[s]).map((s) => `the stack: there is no ${s} service (compose.agent-sandboxes.yml isn't among the files)`);
  return [
    ...missing,
    ...checkG1(c).map((p) => `G1, only sandbox-guard and sandbox-manager mount the guard-socket volume: it is ${p}`),
    ...checkDockerSocket(c).map((p) => `G7, only sandbox-guard mounts the Docker socket or reaches the engine: it is ${p}`),
    ...checkG9(c).map((p) => `G9, nothing else reaches the engine, the host or the guard's and the manager's namespaces: ${p}`),
  ];
}

async function main() {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  let config;
  try {
    config = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch (error) {
    console.log(`G11_UNREADABLE the compose config on stdin isn't JSON (${error instanceof Error ? error.message.slice(0, 120) : "error"})`);
    process.exit(2);
  }
  if (!config || typeof config !== "object" || Array.isArray(config) || !config.services || typeof config.services !== "object" || typeof config.name !== "string") {
    console.log("G11_UNREADABLE the JSON on stdin isn't a resolved compose config (no name or services)");
    process.exit(2);
  }
  const problems = checkG11(config);
  for (const problem of problems) console.log(`G11_REFUSED ${problem.replace(/[\r\n]+/g, " ")}`);
  if (problems.length > 0) process.exit(1);
  console.log("G11_OK");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
