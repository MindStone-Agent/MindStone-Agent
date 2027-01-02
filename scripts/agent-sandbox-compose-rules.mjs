// The per-agent stack's compose rules (#396; plan v2.2 2.20's G1, G7 and G9, as 2.24 C2 rules G11, and G9A, the
// allowlist ruled after S5b1's review), in one module. install-stack.sh's G11 check runs it in the gateway image just
// built, on every per-agent run, with the stack resolved twice on stdin as {"full": FULL, "base": BASE}: FULL is every
// file the installer uses, BASE the same without compose.override.yml, both with every profile on, as `docker compose
// config --format json --no-env-resolution` prints them. scripts/smoke-agent-sandbox-compose.mjs imports the same rules,
// so there is one copy. No engine, no network, no files: it reads stdin only when run as a script, and nothing when
// imported.
//
//   node scripts/agent-sandbox-compose-rules.mjs < input.json
//
// prints "G11_OK" and exits 0; or one "G11_REFUSED <rule>: <problem>" line per problem (each names the service) and
// exits 1; or one "G11_UNREADABLE <why>" line, with a fixed reason and nothing of the input, and exits 2 when stdin
// isn't that.
//
// G9A is an allowlist: compose.override.yml may change settings, but every host path a service gets in FULL (a bind's
// source, a bind-backed volume's device, a file secret's or config's file, a build context) must be the same in BASE.
// What reaches the engine from the stack's own files is checked statically by scripts/smoke-agent-sandbox-compose.mjs,
// not here.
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
// A value with its object keys sorted, as text: two definitions compare equal whatever order compose printed them in.
const sortKeys = (v) => (Array.isArray(v) ? v.map(sortKeys) : v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, sortKeys(v[k])])) : v);
export const canon = (v) => JSON.stringify(sortKeys(v) ?? null);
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

// The kinds of top-level definition a service can get a host file from, and where compose mounts one by default.
export const FILE_KINDS = ["secrets", "configs"];
const DEFAULT_TARGET = { secrets: (source) => `/run/secrets/${source}`, configs: (source) => `/${source}` };

// The host paths a service gets, each with where it lands: a bind's source, a bind-backed volume's device, and a file
// secret's or config's file.
export function hostPathsOf(c, s) {
  const out = [];
  for (const m of mounts(s)) {
    if (m?.type === "bind" && typeof m.source === "string") out.push({ path: m.source, target: String(m.target) });
    if (m?.type === "volume") {
      const device = bindDevice(c.volumes?.[m.source]);
      if (typeof device === "string") out.push({ path: device, target: String(m.target) });
    }
  }
  for (const kind of FILE_KINDS) {
    for (const entry of s?.[kind] ?? []) {
      const source = typeof entry === "string" ? entry : entry?.source;
      const file = c[kind]?.[source]?.file;
      if (typeof file === "string") out.push({ path: file, target: String((typeof entry === "object" && entry?.target) || DEFAULT_TARGET[kind](source)) });
    }
  }
  return out;
}
const hostKey = (h) => `${h.path}\u0000${h.target}`;
const buildOf = (s) => (s?.build && typeof s.build === "object" ? s.build : undefined);
// A Dockerfile outside its build context: an absolute path not inside the context, or a relative one that climbs out.
const dockerfileOutside = (b) => {
  const f = b?.dockerfile;
  if (typeof f !== "string") return false;
  if (f.startsWith("/")) return typeof b.context !== "string" || !b.context.startsWith("/") || !within(normPath(b.context), normPath(f));
  return normPath(f).split("/")[0] === "..";
};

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
// guard socket's volume by another name. These are settings: an override may not add them either.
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

// G9A: every host path a service gets in FULL is one it gets, at the same place, in BASE (the stack without
// compose.override.yml); every build context, additional context and Dockerfile outside the context is BASE's; every
// top-level file secret or config, and every top-level bind-backed volume, is BASE's exactly. So an override can't add
// a host path, whatever the path.
const ONLY = "which only compose.override.yml adds: in per-agent mode an override can't add a host path";
export function checkG9A(full, base) {
  const bad = [];
  for (const [name, s] of services(full)) {
    const b = base.services?.[name];
    const have = new Set(hostPathsOf(base, b).map(hostKey));
    for (const h of hostPathsOf(full, s)) if (!have.has(hostKey(h))) bad.push(`${name} gets the host path ${h.path} at ${h.target}, ${ONLY}`);
    const fb = buildOf(s);
    const bb = buildOf(b);
    if (fb) {
      if (fb.context !== bb?.context) bad.push(`${name} builds from ${fb.context}, ${ONLY}`);
      if (canon(fb.additional_contexts ?? {}) !== canon(bb?.additional_contexts ?? {})) bad.push(`${name} builds with the additional contexts ${show(fb.additional_contexts)}, ${ONLY}`);
      if (dockerfileOutside(fb) && (fb.dockerfile !== bb?.dockerfile || fb.context !== bb?.context)) bad.push(`${name} builds with the Dockerfile ${fb.dockerfile}, outside its context, ${ONLY}`);
    }
  }
  for (const kind of FILE_KINDS) {
    for (const [key, v] of Object.entries(full[kind] ?? {})) {
      if (typeof v?.file === "string" && canon(v) !== canon(base[kind]?.[key])) bad.push(`the top-level ${kind.slice(0, -1)} ${key} reads the host file ${v.file}, ${ONLY}`);
    }
  }
  for (const [key, v] of Object.entries(full.volumes ?? {})) {
    const device = bindDevice(v);
    if (typeof device === "string" && canon(v) !== canon(base.volumes?.[key])) bad.push(`the top-level volume ${key} binds the host path ${device}, ${ONLY}`);
  }
  return bad;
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
    ...checkG9A(full, base).map((p) => `G9A, ${p}`),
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
  console.log("G11_OK");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
