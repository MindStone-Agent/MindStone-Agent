// The per-agent stack's compose rules (#396; plan v2.2 2.20's G1, G7 and G9, as 2.24 C2 rules G11, and G9K, the key
// allowlist ruled after S5b1's second review), in one module. install-stack.sh's G11 check runs it in the gateway image
// built from the stack's own files (without compose.override.yml), on every per-agent run, before anything that reads
// the override is built, pulled or run, with the stack resolved twice on stdin as {"full": FULL, "base": BASE}: FULL is
// every file the installer uses, BASE the same without compose.override.yml, both with every profile on, as `docker
// compose config --format json --no-env-resolution` prints them. scripts/smoke-agent-sandbox-compose.mjs imports the
// same rules, so there is one copy. No engine, no network, no files: it reads stdin only when run as a script, and
// nothing when imported.
//
//   node scripts/agent-sandbox-compose-rules.mjs < input.json
//
// prints any "G11_WARN <text>" lines (a port an override publishes on every address), then "G11_OK", and exits 0; or
// one "G11_REFUSED <rule>: <problem>" line per problem (each names the service, or the top-level key) and exits 1; or
// one "G11_UNREADABLE <why>" line, with a fixed reason and nothing of the input, and exits 2 when stdin isn't that.
//
// G9K: in per-agent mode compose.override.yml is untrusted input, so the rule doesn't list dangers: FULL must equal
// BASE key by key, except a short positive list (MAY_CHANGE below, with its conditions; the GPU reservation on ollama;
// new services of a fixed shape; new plain named volumes). Nothing of sandbox-guard or sandbox-manager may differ. G1,
// G7's mounts, G9's settings and the engine containment (no service's bind or bind-backed volume reaches the engine,
// but the guard's own socket bind) run on FULL too, as defense in depth: the containment also refuses an engine path
// the stack's own files get from .env (MINDSTONE_MONGO_DATA=/var/lib/docker), which BASE has as well.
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
const isObj = (v) => Boolean(v) && typeof v === "object" && !Array.isArray(v);
// A value with its object keys sorted, as text: two definitions compare equal whatever order compose printed them in.
const sortKeys = (v) => (Array.isArray(v) ? v.map(sortKeys) : isObj(v) ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, sortKeys(v[k])])) : v);
export const canon = (v) => JSON.stringify(sortKeys(v) ?? null);
// Empty: nothing set (null, "", [] or {}). prune: a value without its empty object keys, at every depth, so a block an
// override only emptied (or compose printed empty) reads as not there; undefined when nothing is left.
const empty = (v) => v == null || v === "" || (Array.isArray(v) && v.length === 0) || (isObj(v) && Object.keys(v).length === 0);
const prune = (v) => {
  if (!isObj(v)) return empty(v) ? undefined : v;
  const out = {};
  for (const [k, x] of Object.entries(v)) {
    const p = prune(x);
    if (p !== undefined) out[k] = p;
  }
  return Object.keys(out).length === 0 ? undefined : out;
};
// environment and labels, as a map whichever form compose printed (a list of K=V, or a map).
const asMap = (x) => {
  if (Array.isArray(x)) return Object.fromEntries(x.map((e) => { const s = String(e); const i = s.indexOf("="); return i < 0 ? [s, null] : [s.slice(0, i), s.slice(i + 1)]; }));
  return isObj(x) ? x : {};
};
// The keys of two maps whose values differ, a key set on one side only included (even with no value: an environment
// key without a value takes the host's at `up`).
const changedKeys = (a, b) => sorted(new Set([...Object.keys(a), ...Object.keys(b)])).filter((k) => (k in a) !== (k in b) || canon(a[k]) !== canon(b[k]));
// A mount reaches the guard's socket folder when it names the guard-socket volume, or any volume that resolves to the
// same engine volume (its name: is <project>_guard-socket).
export const isGuardSocket = (c, m) => m?.type === "volume" && typeof m.source === "string" && (m.source === "guard-socket" || c.volumes?.[m.source]?.name === guardVolumeName(c));
export const SOCKET_TARGET = "/var/run/docker.sock";
export const GUARD_SOCKET_TARGET = "/run/mindstone-guard";
export const normPath = (p) => posix.normalize(String(p)).replace(/(.)\/+$/, "$1");
export const within = (outer, inner) => outer === "/" || inner === outer || inner.startsWith(`${outer}/`);
// A local volume bound to a host folder (driver_opts o has bind or rbind): its device.
export const bindDevice = (v) => (String(v?.driver_opts?.o ?? "").split(",").some((o) => ["bind", "rbind"].includes(o.trim())) ? v.driver_opts.device : undefined);
export const holders = (c, test) => sorted(services(c).filter(([, s]) => mounts(s).some(test)).map(([n]) => n));
export const guardSocketMounts = (c, name) => mounts(c.services?.[name]).filter((m) => isGuardSocket(c, m));

// What reaches the engine (S2-2's containment rule): a host path reaches it when it equals, contains or is inside one
// of the engine's paths: its sockets, its data and state folders, containerd's (whose socket is as much root on the
// host), and the guard's own socket source. `/` contains all of them, and a rootless engine's data
// (~/.local/share/docker) counts wherever it is. A mount's host paths are a bind's source and, for a volume, its device
// when the volume is a local bind.
export const ENGINE_PATHS = ["/var/run/docker.sock", "/run/docker.sock", "/var/lib/docker", "/run/docker", "/var/run/docker", "/run/containerd", "/var/run/containerd", "/var/lib/containerd"];
export const guardSocketSource = (c) => mounts(c.services?.[GUARD]).find((m) => m?.type === "bind" && m.target === SOCKET_TARGET)?.source;
export const enginePaths = (c) => [...ENGINE_PATHS, guardSocketSource(c)].filter((p) => typeof p === "string" && p.startsWith("/")).map(normPath);
export const reachesEnginePath = (c, p) => {
  if (typeof p !== "string" || !p.startsWith("/")) return false;
  const h = normPath(p);
  return h === "/" || /(^|\/)\.local\/share\/docker(\/|$)/.test(h) || enginePaths(c).some((e) => within(h, e) || within(e, h));
};
export const hostPaths = (c, m) => (m?.type === "bind" ? [m.source] : m?.type === "volume" ? [bindDevice(c.volumes?.[m.source])] : []).filter((p) => typeof p === "string");
export const reachesEngine = (c, m) => hostPaths(c, m).some((p) => reachesEnginePath(c, p));
// The engine containment: no mount but the guard's socket bind, and no top-level volume, reaches the engine.
export function engineReach(c) {
  const bad = [];
  for (const [name, s] of services(c)) {
    for (const m of mounts(s)) {
      if (name === GUARD && m?.type === "bind" && m.target === SOCKET_TARGET) continue;
      for (const p of hostPaths(c, m)) if (reachesEnginePath(c, p)) bad.push(m.type === "bind" ? `${name} binds ${p}` : `${name} mounts volume ${m.source}, a bind of ${p}`);
    }
  }
  for (const [key, v] of Object.entries(c.volumes ?? {})) {
    const device = bindDevice(v);
    if (typeof device === "string" && reachesEnginePath(c, device)) bad.push(`volume ${key} binds ${device}`);
  }
  return bad;
}

// G1: the set of services that mount the volume is exactly the guard and the manager, over every service.
export function checkG1(c) {
  const h = holders(c, (m) => isGuardSocket(c, m));
  return same(h, [GUARD, MANAGER]) ? [] : [`mounted by ${show(h)}`];
}

// G7's mounts: the guard's are exactly the Docker socket's bind and its own socket folder, the guard-socket volume.
export function checkGuardMounts(c) {
  const m = mounts(c.services?.[GUARD]);
  const ok = same(sorted(m.map((x) => `${x?.type}:${x?.target}`)), [`bind:${SOCKET_TARGET}`, `volume:${GUARD_SOCKET_TARGET}`]) &&
    m.filter((x) => x?.type === "volume").every((x) => isGuardSocket(c, x));
  return ok ? [] : [`they are ${show(m.map((x) => `${x?.type}:${x?.source}:${x?.target}`))}`];
}

// G9: no service gets the host's or the guard's and the manager's namespaces, the host's privileges or devices, or the
// guard socket's volume by another name.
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
    if (name !== GUARD && s.device_cgroup_rules?.length) bad.push(`${name} has device_cgroup_rules ${show(s.device_cgroup_rules)}`);
    const opts = (s.security_opt ?? []).map(String).filter((o) => o.includes("unconfined") || o.includes("systempaths"));
    if (opts.length) bad.push(`${name} has security_opt ${show(opts)}`);
  }
  for (const [key, v] of Object.entries(c.volumes ?? {})) {
    if (key !== "guard-socket" && v?.name === at) bad.push(`volume ${key} is named ${at}`);
  }
  const own = c.volumes?.["guard-socket"];
  if (!own || own.name !== at || own.external) bad.push(`guard-socket itself is ${show(own)}, not the stack's own ${at}`);
  return bad;
}

// ---- G9K: an override changes only the allowed keys ------------------------------------------------------------------
// The keys an override may change on a service the stack has (the value changed, added or removed), each with its
// condition below: environment and labels keep the installer's and the stack's own keys; deploy may differ only in
// resources.limits (cpus, memory and pids), and on ollama in the GPU reservation.
export const MAY_CHANGE = ["environment", "ports", "restart", "logging", "healthcheck", "mem_limit", "memswap_limit", "cpus", "pids_limit", "deploy", "extra_hosts", "dns", "dns_search", "labels"];
// The environment keys that belong to the installer and .env.
export const INSTALLER_ENV = ["NODE_OPTIONS", "NODE_UNIQUE_ID", "LD_PRELOAD", "LD_LIBRARY_PATH"];
const installerEnv = (k) => INSTALLER_ENV.includes(k) || k.startsWith("MINDSTONE_");
const stackLabel = (k) => k.startsWith("com.mindstone.") || k.startsWith("com.docker.compose.");
export const LIMIT_KEYS = ["cpus", "memory", "pids"];
// The GPU exception: ollama only; each entry driver nvidia, capabilities a non-empty subset of these, and optionally
// count or device_ids.
export const GPU_SERVICE = "ollama";
export const GPU_CAPABILITIES = ["gpu", "compute", "utility"];
const GPU_ENTRY_KEYS = ["driver", "capabilities", "count", "device_ids"];
// A service only compose.override.yml has may have these keys and MAY_CHANGE's (with their conditions; no GPU).
export const NEW_SERVICE_KEYS = ["image", "command", "entrypoint", "volumes", "networks"];
// The stack's networks a new service may not join.
export const CLOSED_NETWORKS = ["sandbox-control", "sandbox"];
const TOP_KINDS = { volumes: "volume", networks: "network", secrets: "secret", configs: "config" };
const NOT_BASE = "differs from the stack without compose.override.yml";

// A GPU reservation entry as the exception allows it (an entry compose printed with an empty key counts without it).
const gpuCapabilitiesOk = (c) => {
  if (!Array.isArray(c)) return false;
  // Compose may print the capabilities as a list of lists.
  const flat = c.flatMap((x) => (Array.isArray(x) ? x : [x]));
  return flat.length > 0 && flat.every((x) => GPU_CAPABILITIES.includes(x));
};
const gpuCountOk = (n) => n === undefined || (typeof n === "number" && Number.isInteger(n) && n >= -1) || (typeof n === "string" && /^(all|[0-9]{1,4})$/.test(n));
export const gpuEntryOk = (e) => {
  const x = isObj(e) ? prune(e) ?? {} : undefined;
  return Boolean(x) && Object.keys(x).every((k) => GPU_ENTRY_KEYS.includes(k)) && x.driver === "nvidia" && gpuCapabilitiesOk(x.capabilities) &&
    gpuCountOk(x.count) && (x.device_ids === undefined || (Array.isArray(x.device_ids) && x.device_ids.every((d) => typeof d === "string")));
};

// environment's and labels' conditions.
function envProblems(name, f, b) {
  return changedKeys(asMap(f), asMap(b)).filter(installerEnv).map((k) => `${name}'s environment ${k} ${NOT_BASE}, and it belongs to the installer and .env`);
}
function labelProblems(name, f, b) {
  return changedKeys(asMap(f), asMap(b)).filter(stackLabel).map((k) => `${name}'s label ${k} ${NOT_BASE}, and com.mindstone. and com.docker.compose. labels belong to the stack`);
}
// deploy's: only resources.limits (cpus, memory and pids), and the GPU reservation on ollama.
function deployProblems(name, f, b) {
  const bad = [];
  const rest = (d) => {
    const c = JSON.parse(JSON.stringify(d ?? {}));
    if (isObj(c.resources)) {
      delete c.resources.limits;
      if (isObj(c.resources.reservations)) delete c.resources.reservations.devices;
    }
    return prune(c);
  };
  if (canon(rest(f)) !== canon(rest(b))) bad.push(`${name}'s deploy ${NOT_BASE} beyond deploy.resources.limits${name === GPU_SERVICE ? " and the GPU reservation" : ""}`);
  const limits = f?.resources?.limits;
  if (canon(limits) !== canon(b?.resources?.limits)) {
    for (const k of Object.keys(isObj(limits) ? limits : {})) if (!LIMIT_KEYS.includes(k)) bad.push(`${name}'s deploy.resources.limits.${k} is set, and only cpus, memory and pids may be limited`);
  }
  const devices = f?.resources?.reservations?.devices;
  if (canon(devices) !== canon(b?.resources?.reservations?.devices)) {
    if (name !== GPU_SERVICE) bad.push(`${name}'s deploy.resources.reservations.devices ${NOT_BASE}, and only ${GPU_SERVICE} may reserve a GPU`);
    else if (devices != null && !Array.isArray(devices)) bad.push(`${name}'s deploy.resources.reservations.devices isn't a list`);
    else (devices ?? []).forEach((e, i) => { if (!gpuEntryOk(e)) bad.push(`${name}'s deploy.resources.reservations.devices entry ${i + 1} isn't driver nvidia with capabilities from gpu, compute and utility, and at most count or device_ids`); });
  }
  return bad;
}
// One changed key of a service: [] when MAY_CHANGE allows it with its conditions, else why not.
function changeProblems(name, key, f, b) {
  if (key === "environment") return envProblems(name, f, b);
  if (key === "labels") return labelProblems(name, f, b);
  if (key === "deploy") return deployProblems(name, f, b);
  if (MAY_CHANGE.includes(key)) return [];
  return [`${name}'s ${key} ${NOT_BASE}, and an override can't change it`];
}
// The first key where two services differ, in key order, or undefined.
const firstDiff = (f, b) => sorted(new Set([...Object.keys(f ?? {}), ...Object.keys(b ?? {})])).find((k) => canon(f?.[k]) !== canon(b?.[k]));

// A top-level volume an override adds is plain when compose resolved it from `name: {}`: {name: <project>_<name>}
// (external false, when compose prints it, counts as not set). The default network compose adds for a service with no
// networks is, the same way, {name: <project>_default}.
const withoutFalseExternal = (v) => {
  const x = isObj(v) ? { ...v } : v;
  if (isObj(x) && x.external === false) delete x.external;
  return x;
};
const plainVolume = (c, key, v) => canon(prune(withoutFalseExternal(v))) === canon({ name: `${c.name}_${key}` });
const plainDefaultNetwork = (c, v) => canon(prune(withoutFalseExternal(v))) === canon({ name: `${c.name}_default` });

// A service only FULL has: NEW_SERVICE_KEYS and MAY_CHANGE's keys (with their conditions, no GPU); its volumes only
// new plain named volumes; its networks only BASE's (but CLOSED_NETWORKS), or compose's default, with no per-network
// settings (an alias could take another service's name).
function newServiceProblems(name, s, full, base) {
  const bad = [];
  const who = `${name}, a service compose.override.yml adds,`;
  const newPlain = new Set(Object.keys(full.volumes ?? {}).filter((k) => !(k in (base.volumes ?? {})) && plainVolume(full, k, full.volumes[k])));
  const baseNets = Object.keys(base.networks ?? {}).filter((n) => !CLOSED_NETWORKS.includes(n));
  for (const key of sorted(Object.keys(s))) {
    const v = s[key];
    if (key === "environment") bad.push(...envProblems(name, v, undefined));
    else if (key === "labels") bad.push(...labelProblems(name, v, undefined));
    // A new service is never ollama (the stack has it), so deploy's conditions refuse it a GPU.
    else if (key === "deploy") bad.push(...deployProblems(name, v, undefined));
    else if (key === "volumes") {
      for (const m of Array.isArray(v) ? v : []) {
        const keysOk = isObj(m) && Object.keys(m).every((k) => ["type", "source", "target", "read_only", "volume"].includes(k)) &&
          (m.volume == null || (isObj(m.volume) && Object.keys(m.volume).every((k) => k === "nocopy")));
        if (!(keysOk && m.type === "volume" && typeof m.source === "string" && newPlain.has(m.source))) {
          bad.push(`${who} mounts ${isObj(m) ? `${m.type} ${m.source ?? "(none)"} at ${m.target}` : "an entry that isn't a mount"}, and such a service mounts only new plain named volumes`);
        }
      }
      if (v != null && !Array.isArray(v)) bad.push(`${who} has volumes that aren't a list`);
    } else if (key === "networks") {
      for (const n of names(v)) {
        const settings = isObj(v) ? v[n] : null;
        if (!((n === "default" || baseNets.includes(n)) && empty(settings))) bad.push(`${who} is on the network ${n}, and such a service joins only the stack's own networks but sandbox-control and sandbox, with no per-network settings`);
      }
    } else if (NEW_SERVICE_KEYS.includes(key) || MAY_CHANGE.includes(key) || empty(prune(v))) continue;
    else bad.push(`${who} has ${key}, which such a service can't have`);
  }
  return bad;
}

// G9K over FULL and BASE: the problems, each naming the service (or the top-level key) and the key.
export function checkG9K(full, base) {
  const bad = [];
  // 1. sandbox-guard and sandbox-manager: no difference at all.
  for (const name of [GUARD, MANAGER]) {
    const key = firstDiff(full.services?.[name], base.services?.[name]);
    if (key !== undefined) bad.push(`${name}'s ${key} ${NOT_BASE}, and the engine guard and the sandbox manager can't be changed`);
  }
  // 2. and 3. every other service.
  for (const [name, s] of services(full)) {
    if (name === GUARD || name === MANAGER) continue;
    const b = base.services?.[name];
    if (!b) {
      bad.push(...newServiceProblems(name, s ?? {}, full, base));
      continue;
    }
    for (const key of sorted(new Set([...Object.keys(s ?? {}), ...Object.keys(b)]))) {
      if (canon(s?.[key]) !== canon(b[key])) bad.push(...changeProblems(name, key, s?.[key], b[key]));
    }
  }
  for (const name of Object.keys(base.services ?? {})) if (!full.services?.[name]) bad.push(`${name} is in the stack without compose.override.yml and not with it`);
  // 4. the top-level volumes, networks, secrets and configs, and every other top-level key: BASE's, but new plain
  // named volumes and compose's default network.
  for (const [kind, one] of Object.entries(TOP_KINDS)) {
    const f = full[kind] ?? {};
    const b = base[kind] ?? {};
    for (const key of sorted(new Set([...Object.keys(f), ...Object.keys(b)]))) {
      if (canon(f[key]) === canon(b[key])) continue;
      const added = key in f && !(key in b);
      if (added && kind === "volumes" && plainVolume(full, key, f[key])) continue;
      if (added && kind === "networks" && key === "default" && plainDefaultNetwork(full, f[key])) continue;
      bad.push(added ? `the top-level ${one} ${key}, which compose.override.yml adds, isn't ${kind === "volumes" ? "a plain named volume ({} and nothing else)" : `one an override may add`}` : `the top-level ${one} ${key} ${NOT_BASE}`);
    }
  }
  for (const key of sorted(new Set([...Object.keys(full), ...Object.keys(base)]))) {
    if (key === "services" || key in TOP_KINDS) continue;
    if (canon(full[key]) !== canon(base[key])) bad.push(`the top-level ${key} ${NOT_BASE}`);
  }
  return bad;
}

// G11's warnings (not refusals): each port an override publishes that BASE doesn't, on every address (no host IP,
// 0.0.0.0 or ::).
const EVERY_ADDRESS = ["", "0.0.0.0", "::", "[::]"];
export function warnG11(full, base) {
  const out = [];
  for (const [name, s] of services(full)) {
    const have = new Set((base.services?.[name]?.ports ?? []).map(canon));
    for (const p of Array.isArray(s?.ports) ? s.ports : []) {
      if (have.has(canon(p))) continue;
      const ip = isObj(p) ? String(p.host_ip ?? "") : "";
      // Every spelling of the unspecified address: "", 0.0.0.0, ::, [::], [::0], ::ffff:0.0.0.0 and the like.
      if (!(ip === "" || EVERY_ADDRESS.includes(ip) || /^\[?(::ffff:)?[0:.]+\]?$/i.test(ip))) continue;
      const port = isObj(p) ? (p.published ?? p.target) : p;
      out.push(`compose.override.yml publishes ${name}'s port ${port} on every address (${ip || "0.0.0.0"}): anyone who can reach this machine can reach it`);
    }
  }
  return out;
}

// G11: every rule above, as "<rule>: <problem>" lines (each problem names its service or volume); none when the stack
// keeps them all. A config without the guard or the manager isn't the per-agent stack at all.
export function checkG11(full, base) {
  const missing = [GUARD, MANAGER].filter((s) => !full.services?.[s]).map((s) => `the stack: there is no ${s} service (compose.agent-sandboxes.yml isn't among the files)`);
  return [
    ...missing,
    ...checkG1(full).map((p) => `G1, only sandbox-guard and sandbox-manager mount the guard-socket volume: it is ${p}`),
    ...checkGuardMounts(full).map((p) => `G7, sandbox-guard's mounts are exactly the Docker socket's bind and the guard-socket volume: ${p}`),
    ...checkG9(full).map((p) => `G9, nothing else reaches the engine, the host or the guard's and the manager's namespaces: ${p}`),
    ...engineReach(full).map((p) => `G9, nothing else reaches the engine, the host or the guard's and the manager's namespaces: ${p}`),
    ...checkG9K(full, base).map((p) => `G9K, an override changes only the allowed keys: ${p}`),
  ];
}

// A resolved compose config: an object with a project name and services.
const isConfig = (x) => Boolean(x) && typeof x === "object" && !Array.isArray(x) && Boolean(x.services) && typeof x.services === "object" && typeof x.name === "string";

async function main() {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  let input;
  try {
    input = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    // A fixed reason: the parser's message quotes the input, which can hold a .env value.
    console.log("G11_UNREADABLE the input on stdin isn't JSON");
    process.exit(2);
  }
  if (!input || typeof input !== "object" || Array.isArray(input) || !isConfig(input.full) || !isConfig(input.base)) {
    console.log("G11_UNREADABLE the JSON on stdin isn't {full, base}, each a resolved compose config (a name and services)");
    process.exit(2);
  }
  const problems = checkG11(input.full, input.base);
  for (const problem of problems) console.log(`G11_REFUSED ${problem.replace(/[\r\n]+/g, " ")}`);
  if (problems.length > 0) process.exit(1);
  for (const warning of warnG11(input.full, input.base)) console.log(`G11_WARN ${warning.replace(/[\r\n]+/g, " ")}`);
  console.log("G11_OK");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
