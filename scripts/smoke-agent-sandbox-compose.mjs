// Agent sandbox compose smoke (#396, S5a): the per-agent stack overlay, deploy/docker/compose.agent-sandboxes.yml, as
// `docker compose config --format json` resolves it, against plan v2.2's rulings G1, G4, G7 to G9, G12 and G13 (2.20)
// and 2.23's S5a points; and text checks of the images' volume-root folders (G5's image half) and of the gateway
// entrypoint's manager token. No engine: `config` only reads the files and the fixture variables below. No ports.
// Run by scripts/smoke-agent-sandbox-compose.sh from the repo root; scripts/smoke-agent-sandbox-compose-mutation.sh
// breaks each rule in a copy of the tree and checks the row named for it fails.
//
// Each row prints "ok <ROW> <text>" or "FAIL <ROW> <text>: <detail>". Why a row passes only by its rule: every check
// compares the resolved value with the exact value the ruling names (a list whole and in order, a set sorted and
// whole), so any other value, an extra entry or a missing one fails it; nothing is "contains" where the ruling says
// "exactly". The rows that check an absence (G1's other services, G9) also run on a hostile fixture that must fail
// them (G1N, G9N), and each fixture row first checks the fixture reached the resolved config: a check that can't fail
// proves nothing. The config is read with every profile on, so a service under a profile is checked too.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const ROOT = process.cwd();
const DEPLOY = join(ROOT, "deploy/docker");
const BASE = join(DEPLOY, "compose.yml");
const OVERLAY = join(DEPLOY, "compose.agent-sandboxes.yml");
const PROJECT_OVERLAYS = ["compose.project.yml", "compose.project-caseless.yml"].map((f) => join(DEPLOY, f)).filter((f) => existsSync(f));
const WORK = mkdtempSync(join(tmpdir(), "mindstone-agent-sandbox-compose."));
process.on("exit", () => rmSync(WORK, { recursive: true, force: true }));

const GUARD = "sandbox-guard";
const MANAGER = "sandbox-manager";
const NEEDS = "run install-stack.sh --agent-sandboxes";
// Every ${...:?} the overlay reads, as the installer writes them to .env. The build contexts are this tree, so nothing
// is fetched.
const FIXTURE = {
  MINDSTONE_INSTALL_ID: "0123456789abcdef0123456789abcdef",
  MINDSTONE_SANDBOX_IMAGE: "mindstone-stack-sandbox:fixture",
  MINDSTONE_DOCKER_SOCKET_GID: "991",
  MINDSTONE_GUARD_SOCKET_GID: "10403",
  MINDSTONE_BUILD_CONTEXT: ROOT,
  CONSOLE_BUILD_CONTEXT: ROOT,
};
const REQUIRED = ["MINDSTONE_INSTALL_ID", "MINDSTONE_SANDBOX_IMAGE", "MINDSTONE_DOCKER_SOCKET_GID", "MINDSTONE_GUARD_SOCKET_GID"];

// The stack's folder: the env files compose.yml names (empty), and a project folder for the project overlays.
const STACK = join(WORK, "stack");
mkdirSync(STACK);
for (const f of ["gateway.env", "console.env", "search.env", "librechat.yaml"]) writeFileSync(join(STACK, f), "");
const PROJECT_DIR = join(WORK, "project");
mkdirSync(join(PROJECT_DIR, ".git"), { recursive: true });

// Only these reach compose: no COMPOSE_* or MINDSTONE_* from the host can change what is checked.
const HOST_ENV = {};
for (const k of ["PATH", "HOME", "TMPDIR", "LANG", "DOCKER_CONFIG", "DOCKER_CONTEXT", "DOCKER_HOST", "XDG_RUNTIME_DIR"]) {
  if (process.env[k] !== undefined) HOST_ENV[k] = process.env[k];
}

function compose(files, args, { env = {}, drop = [] } = {}) {
  const e = { ...HOST_ENV, ...FIXTURE, ...env };
  for (const k of drop) delete e[k];
  const r = spawnSync("docker", ["compose", "--project-directory", STACK, ...files.flatMap((f) => ["-f", f]), ...args], { env: e, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  if (r.error) throw new Error(`docker compose could not run: ${r.error.message}`);
  return { status: r.status, stdout: r.stdout ?? "", out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
}

// The resolved config. profiles "all": every profile the files define is on (so every service is in it); "none": the
// default, as `up` runs it.
function load(files, { profiles = "all", env = {} } = {}) {
  let list = "";
  if (profiles === "all") {
    const p = compose(files, ["config", "--profiles"], { env });
    if (p.status !== 0) throw new Error(`config --profiles failed (exit ${p.status}): ${p.out.trim()}`);
    list = p.stdout.split("\n").map((s) => s.trim()).filter(Boolean).join(",");
  }
  const r = compose(files, ["config", "--format", "json"], { env: { ...env, COMPOSE_PROFILES: list } });
  if (r.status !== 0) throw new Error(`config failed (exit ${r.status}): ${r.out.trim()}`);
  return { config: JSON.parse(r.stdout), profiles: list };
}

let failed = 0;
function row(id, text, problems) {
  const list = (Array.isArray(problems) ? problems : [problems]).filter(Boolean);
  if (list.length === 0) console.log(`ok ${id} ${text}`);
  else {
    failed += 1;
    console.log(`FAIL ${id} ${text}: ${list.join("; ")}`);
  }
}

const show = (v) => JSON.stringify(v);
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const sorted = (a) => [...a].sort();
const names = (x) => (x == null ? [] : Array.isArray(x) ? x.map(String) : Object.keys(x));
const services = (c) => Object.entries(c.services ?? {});
const mounts = (s) => s?.volumes ?? [];
const guardVolumeName = (c) => `${c.name}_guard-socket`;
// A mount reaches the guard's socket folder when it names the guard-socket volume, or any volume that resolves to the
// same engine volume (its name: is <project>_guard-socket).
const isGuardSocket = (c, m) => m?.type === "volume" && typeof m.source === "string" && (m.source === "guard-socket" || c.volumes?.[m.source]?.name === guardVolumeName(c));
// The same test as smoke-sandbox.sh's socket rows.
const isDockerSocket = (m) => String(m?.source ?? "").includes("docker.sock") || String(m?.target ?? "").includes("docker.sock");
const holders = (c, test) => sorted(services(c).filter(([, s]) => mounts(s).some(test)).map(([n]) => n));
const guardSocketMounts = (c, name) => mounts(c.services?.[name]).filter((m) => isGuardSocket(c, m));
const noNewPrivileges = (s) => (s?.security_opt ?? []).some((o) => /^no-new-privileges(?:[:=]true)?$/.test(o));
const engineData = (p) => /^\/var\/lib\/docker(\/|$)/.test(String(p ?? "")) || /\/\.local\/share\/docker(\/|$)/.test(String(p ?? ""));
const hardened = (s) => [
  s.read_only !== true && "the root is writable",
  !same(s.cap_drop, ["ALL"]) && `cap_drop ${show(s.cap_drop)}`,
  s.cap_add?.length && `cap_add ${show(s.cap_add)}`,
  s.privileged && "privileged",
  !noNewPrivileges(s) && `security_opt ${show(s.security_opt)}`,
];

// G1: the set of services that mount the volume is exactly the guard and the manager, over every service.
function checkG1(c) {
  const h = holders(c, (m) => isGuardSocket(c, m));
  return same(h, [GUARD, MANAGER]) ? [] : [`mounted by ${show(h)}`];
}

// G7, as [text, problems] rows, so the override run can check the same.
function checkG7(c) {
  const g = c.services?.[GUARD];
  if (!g) return [["the guard exists", ["no sandbox-guard service"]]];
  const env = g.environment ?? {};
  const target = guardSocketMounts(c, GUARD)[0]?.target;
  const sock = env.MINDSTONE_GUARD_SOCKET;
  const dockerHolders = holders(c, isDockerSocket);
  return [
    ["the guard's user is exactly 65534:65534", g.user === "65534:65534" ? [] : [`user ${show(g.user)}`]],
    ["the guard's groups are exactly the docker socket's gid and the guard socket's gid",
      same(names(g.group_add), [FIXTURE.MINDSTONE_DOCKER_SOCKET_GID, FIXTURE.MINDSTONE_GUARD_SOCKET_GID]) ? [] : [`group_add ${show(g.group_add)}`]],
    ["the guard has network_mode none and no network",
      [g.network_mode !== "none" && `network_mode ${show(g.network_mode)}`, names(g.networks).length > 0 && `networks ${show(names(g.networks))}`, g.ports?.length && `ports ${show(g.ports)}`]],
    ["the guard's root is read-only, with no capabilities and no new privileges", hardened(g)],
    ["MINDSTONE_GUARD_SOCKET is inside the guard's guard-socket mount at /run/mindstone-guard",
      target === "/run/mindstone-guard" && typeof sock === "string" && sock.startsWith(`${target}/`) && !sock.split("/").includes("..")
        ? [] : [`mount ${show(target)}, MINDSTONE_GUARD_SOCKET ${show(sock)}`]],
    ["the guard's environment has no NODE_OPTIONS or NODE_UNIQUE_ID, and it reads no env file",
      [...["NODE_OPTIONS", "NODE_UNIQUE_ID"].filter((k) => k in env).map((k) => `${k} is set`), g.env_file?.length && `env_file ${show(g.env_file)}`]],
    ["the Docker socket is mounted only in sandbox-guard", same(dockerHolders, [GUARD]) ? [] : [`mounted by ${show(dockerHolders)}`]],
  ];
}

// G9: nothing reaches the guard's or the manager's namespaces or the engine's data another way.
function checkG9(c) {
  const bad = [];
  const at = guardVolumeName(c);
  for (const [name, s] of services(c)) {
    if (s.volumes_from?.length) bad.push(`${name} has volumes_from ${show(s.volumes_from)}`);
    for (const key of ["pid", "ipc", "network_mode"]) {
      const v = String(s[key] ?? "");
      if (/^(service|container):/.test(v)) bad.push(`${name} has ${key}: ${v}`);
    }
    if (s.pid === "host") bad.push(`${name} has pid: host`);
    for (const m of mounts(s)) if (m.type === "bind" && engineData(m.source)) bad.push(`${name} binds ${m.source}`);
  }
  for (const [key, v] of Object.entries(c.volumes ?? {})) {
    if (key !== "guard-socket" && v?.name === at) bad.push(`volume ${key} is named ${at}`);
    if (engineData(v?.driver_opts?.device)) bad.push(`volume ${key} is the engine's folder ${v.driver_opts.device}`);
  }
  const own = c.volumes?.["guard-socket"];
  if (!own || own.name !== at || own.external) bad.push(`guard-socket itself is ${show(own)}, not the stack's own ${at}`);
  return bad;
}

// The folders a Dockerfile's RUN lines make with `install -d` (owner, group, mode) or `mkdir` (existence only).
function dirsMade(file) {
  const text = readFileSync(join(ROOT, file), "utf8");
  const joined = text.split("\n").filter((l) => !/^\s*#/.test(l)).join("\n").replace(/\\\n/g, " ");
  const made = new Map();
  for (const instruction of joined.split("\n")) {
    const run = /^\s*RUN\s+(.*)$/i.exec(instruction);
    if (!run) continue;
    for (const command of run[1].split(/&&|;/)) {
      const words = command.trim().split(/\s+/);
      if (words[0] === "install" && words.includes("-d")) {
        const opts = { owner: "root", group: "root", mode: "0755" };
        const flag = { "-o": "owner", "-g": "group", "-m": "mode" };
        const paths = [];
        for (let i = 1; i < words.length; i += 1) {
          if (words[i] === "-d") continue;
          if (flag[words[i]]) { opts[flag[words[i]]] = words[i + 1]; i += 1; continue; }
          paths.push(words[i]);
        }
        for (const p of paths) made.set(p, opts);
      } else if (words[0] === "mkdir") {
        for (const p of words.slice(1).filter((w) => !w.startsWith("-"))) if (!made.has(p)) made.set(p, { owner: "root", group: "root", mode: "0755" });
      }
    }
  }
  return { made, text };
}
const modeOf = (d) => (d && /^[0-7]{3,4}$/.test(d.mode) ? parseInt(d.mode, 8) : -1);

// ---- The overlay, resolved ----------------------------------------------------------------------------------------
let all;
let none;
try {
  all = load([BASE, OVERLAY]);
  none = load([BASE, OVERLAY], { profiles: "none" });
} catch (error) {
  console.log(`FAIL CONFIG compose.yml with compose.agent-sandboxes.yml resolves: ${error.message}`);
  process.exit(1);
}
const c = all.config;
const guard = c.services?.[GUARD] ?? {};
const manager = c.services?.[MANAGER] ?? {};
const gateway = c.services?.gateway ?? {};
const egress = c.services?.egress ?? {};
row("CONFIG", "every profile is on, so every service is checked", ["ollama", "shared-sandbox"].filter((p) => !all.profiles.split(",").includes(p)).map((p) => `profile ${p} is not on (${show(all.profiles)})`));

row("G1", "only sandbox-guard and sandbox-manager mount the guard-socket volume", checkG1(c));

// G4. The guard mounts first (ORDER below) and copies its image's folder (65534, 0711: G5) into the new volume: with
// nocopy there, the volume's root would be root's and the guard couldn't make its socket.
const gm = guardSocketMounts(c, GUARD);
const mm = guardSocketMounts(c, MANAGER);
row("G4", "the guard's guard-socket mount is read-write at /run/mindstone-guard and copies the image's folder",
  gm.length === 1 && gm[0].read_only !== true && gm[0].target === "/run/mindstone-guard" && gm[0].volume?.nocopy !== true ? [] : [show(gm)]);
row("G4", "the manager's guard-socket mount is read-only", mm.length === 1 && mm[0].read_only === true ? [] : [show(mm)]);
row("G4", "the manager's guard-socket mount has nocopy", mm.length === 1 && mm[0].volume?.nocopy === true ? [] : [show(mm)]);

for (const [text, problems] of checkG7(c)) row("G7", text, problems);
const control = dirsMade("sandbox/control/Dockerfile.manager");
row("G7", "the control image sets neither NODE_OPTIONS nor NODE_UNIQUE_ID",
  control.text.split("\n").filter((l) => /^\s*(ENV|ARG)\b.*\b(NODE_OPTIONS|NODE_UNIQUE_ID)\b/.test(l)));

// G8, the compose half. The gid 1000 is the gateway's (its image's node user), which owns the token 0640 (ENTRY below):
// the manager reads the token through it and mounts nothing else that group could reach (ruling 7).
const mv = mounts(manager);
const managerToken = mv.filter((m) => m.source === "manager-token");
row("G8", "the manager's user is exactly 10402:10402", manager.user === "10402:10402" ? [] : [`user ${show(manager.user)}`]);
row("G8", "the manager's groups are exactly the guard socket's gid and 1000",
  same(names(manager.group_add), [FIXTURE.MINDSTONE_GUARD_SOCKET_GID, "1000"]) ? [] : [`group_add ${show(manager.group_add)}`]);
row("G8", "the manager's root is read-only, with no capabilities and no new privileges", hardened(manager));
row("G8", "the manager mounts no Docker socket", mv.filter(isDockerSocket).map((m) => `${m.source}:${m.target}`));
row("G8", "the manager is on sandbox-control only",
  [!same(names(manager.networks), ["sandbox-control"]) && `networks ${show(names(manager.networks))}`, manager.network_mode && `network_mode ${show(manager.network_mode)}`]);
row("G8", "the manager's mounts are exactly the guard-socket, manager-token and egress-networks volumes",
  [!same(sorted(mv.map((m) => `${m.type}:${m.source}`)), ["volume:egress-networks", "volume:guard-socket", "volume:manager-token"]) && `mounts ${show(mv.map((m) => `${m.type}:${m.source}:${m.target}`))}`,
    manager.tmpfs?.length && `tmpfs ${show(manager.tmpfs)}`]);
row("G8", "the manager mounts manager-token read-only", managerToken.length === 1 && managerToken[0].read_only === true ? [] : [show(managerToken)]);

row("G9", "no volumes_from, pid/ipc/network_mode service: or container:, pid: host, engine-data bind, or other volume named <project>_guard-socket", checkG9(c));

const gv = c.volumes?.["guard-socket"];
row("G12", "the guard-socket volume has no labels", gv ? (Object.keys(gv.labels ?? {}).length === 0 ? [] : [`labels ${show(gv.labels)}`]) : ["no guard-socket volume"]);

// G13. The path is the control image's (COPY into /app/control), so the entrypoint runs the guard and nothing else.
row("G13", "the guard's entrypoint is exactly node --disallow-code-generation-from-strings /app/control/guard.mjs",
  [!same(guard.entrypoint, ["node", "--disallow-code-generation-from-strings", "/app/control/guard.mjs"]) && `entrypoint ${show(guard.entrypoint)}`,
    guard.command?.length && `command ${show(guard.command)}`,
    guard.build?.dockerfile !== "sandbox/control/Dockerfile.manager" && `built from ${show(guard.build?.dockerfile)}`,
    !/^COPY\s.*\bsandbox\/control\/guard\.mjs\b.*\s\/app\/control\/\s*$/m.test(control.text) && "the control image doesn't copy guard.mjs into /app/control/"]);

for (const [svc, role] of [["gateway", "gateway"], ["egress", "egress"]]) {
  const l = c.services?.[svc]?.labels ?? {};
  row("R5", `${svc} carries com.mindstone.stack=<install id> and com.mindstone.stack.role=${role}`,
    [l["com.mindstone.stack"] !== FIXTURE.MINDSTONE_INSTALL_ID && `com.mindstone.stack ${show(l["com.mindstone.stack"])}`,
      l["com.mindstone.stack.role"] !== role && `com.mindstone.stack.role ${show(l["com.mindstone.stack.role"])}`]);
}

// The profile: with every profile on, the shared sandbox carries exactly shared-sandbox; with none on (as `up` runs),
// it isn't started (compose leaves it out of the config; a compose that lists it must still show the profile).
const shared = c.services?.sandbox;
const sharedOff = none.config.services?.sandbox;
row("PROFILE", "the shared sandbox is under the shared-sandbox profile",
  [!same(shared?.profiles, ["shared-sandbox"]) && `profiles ${show(shared?.profiles)}`,
    sharedOff !== undefined && !same(sharedOff.profiles, ["shared-sandbox"]) && `with no profile on, sandbox is there with profiles ${show(sharedOff.profiles)}`]);

const onControl = sorted(services(c).filter(([, s]) => names(s.networks).includes("sandbox-control")).map(([n]) => n));
row("NET", "sandbox-control is internal", c.networks?.["sandbox-control"]?.internal === true ? [] : [show(c.networks?.["sandbox-control"])]);
row("NET", "only the gateway and the manager are on sandbox-control", same(onControl, ["gateway", MANAGER]) ? [] : [show(onControl)]);

// The gateway's environment, each value checked against what the manager and the mounts say, not only its presence.
const ge = gateway.environment ?? {};
const me = manager.environment ?? {};
const ee = egress.environment ?? {};
const at = (s, source) => mounts(s).filter((m) => m.source === source);
const dir = (p) => String(p ?? "").replace(/\/[^/]*$/, "");
const TOKEN = "/run/mindstone-manager/token";
const MAP = "/run/mindstone-egress-map/networks.json";
const gwToken = at(gateway, "manager-token");
const gwMap = at(gateway, "egress-networks");
const egMap = at(egress, "egress-networks");
row("GWENV", "the gateway's MINDSTONE_SANDBOX_MANAGER_URL and MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE reach the manager and its token",
  [ge.MINDSTONE_SANDBOX_MANAGER_URL !== `http://${MANAGER}:${me.MINDSTONE_MANAGER_PORT}` && `url ${show(ge.MINDSTONE_SANDBOX_MANAGER_URL)}, manager port ${show(me.MINDSTONE_MANAGER_PORT)}`,
    (ge.MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE !== TOKEN || me.MINDSTONE_MANAGER_TOKEN_FILE !== TOKEN) && `token files ${show([ge.MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE, me.MINDSTONE_MANAGER_TOKEN_FILE])}`,
    !(gwToken.length === 1 && gwToken[0].target === dir(TOKEN) && gwToken[0].read_only !== true) && `the gateway's manager-token mount ${show(gwToken)} (read-write at ${dir(TOKEN)})`,
    !(managerToken.length === 1 && managerToken[0].target === dir(TOKEN)) && `the manager's manager-token mount ${show(managerToken)}`]);
row("GWENV", "the gateway's MINDSTONE_EGRESS_NETWORK_MAP is the manager's map, mounted read-only",
  [(ge.MINDSTONE_EGRESS_NETWORK_MAP !== MAP || me.MINDSTONE_EGRESS_NETWORK_MAP !== MAP) && `maps ${show([ge.MINDSTONE_EGRESS_NETWORK_MAP, me.MINDSTONE_EGRESS_NETWORK_MAP])}`,
    !(gwMap.length === 1 && gwMap[0].target === dir(MAP) && gwMap[0].read_only === true) && `the gateway's egress-networks mount ${show(gwMap)}`]);
row("GWENV", "the gateway has the sandbox limits, the same as the manager's",
  ["MINDSTONE_SANDBOX_MEMORY", "MINDSTONE_SANDBOX_CPUS", "MINDSTONE_SANDBOX_PIDS", "MINDSTONE_SANDBOX_WORKSPACE_SIZE", "MINDSTONE_SANDBOX_MAX_RUNNING"]
    .filter((k) => !ge[k] || ge[k] !== me[k]).map((k) => `${k} ${show(ge[k])} (manager ${show(me[k])})`));
row("GWENV", "egress has MINDSTONE_EGRESS_NETWORK_MAP, the manager's map, mounted read-only",
  [ee.MINDSTONE_EGRESS_NETWORK_MAP !== MAP && `map ${show(ee.MINDSTONE_EGRESS_NETWORK_MAP)}`,
    !(egMap.length === 1 && egMap[0].target === dir(MAP) && egMap[0].read_only === true) && `egress's egress-networks mount ${show(egMap)}`]);

// ORDER. The manager's guard-socket and manager-token mounts are nocopy: a nocopy mount made first leaves a new named
// volume empty and root's, so the guard (65534) couldn't make its socket and the gateway (node) couldn't write the
// token. depends_on makes compose create and start the guard and the gateway first; their mounts copy their images'
// folders (65534 0711, node 0750), and the volumes keep those owners.
row("ORDER", "the manager starts after sandbox-guard and gateway", [GUARD, "gateway"].filter((d) => !names(manager.depends_on).includes(d)).map((d) => `no depends_on ${d}`));

// REQ. The same files load with every variable set (above), so each failure here is its missing variable's.
for (const v of REQUIRED) {
  const r = compose([BASE, OVERLAY], ["config", "--format", "json"], { drop: [v] });
  row("REQ", `config without ${v} fails with "${NEEDS}"`,
    r.status !== 0 && r.out.includes(v) && r.out.includes(NEEDS) ? [] : [`exit ${r.status}: ${r.out.trim().slice(0, 300)}`]);
}

// ---- compose.yml alone: today's shared-sandbox stack keeps today's rule ---------------------------------------------
try {
  const b = load([BASE]).config;
  const sock = holders(b, isDockerSocket);
  row("BASE", "compose.yml alone: no service mounts the Docker socket, and there is no sandbox-guard, sandbox-manager or guard-socket",
    [sock.length > 0 && `the Docker socket is mounted by ${show(sock)}`,
      ...[GUARD, MANAGER].filter((s) => b.services?.[s]).map((s) => `${s} exists`),
      b.volumes?.["guard-socket"] && "the guard-socket volume exists",
      !b.services?.sandbox && "no shared sandbox",
      b.services?.sandbox?.profiles?.length && `the shared sandbox is under profiles ${show(b.services.sandbox.profiles)}`]);
  row("BASE", "compose.yml alone: the gateway has no manager token file, so its entrypoint writes none",
    "MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE" in (b.services?.gateway?.environment ?? {}) ? ["MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE is set"] : []);
} catch (error) {
  row("BASE", "compose.yml alone resolves", [error.message]);
}

// ---- With compose.override.yml and the project overlays, in the installer's order ------------------------------------
// compose.yml, compose.override.yml, compose.agent-sandboxes.yml, then the project overlays (the order the overlay's
// header gives and install-stack.sh's dc() will use in S5b: the project folder's binds last).
function withOverride(yaml) {
  const d = mkdtempSync(join(WORK, "override."));
  const f = join(d, "compose.override.yml");
  writeFileSync(f, yaml);
  return load([BASE, f, OVERLAY, ...PROJECT_OVERLAYS], { env: { MINDSTONE_PROJECT_DIR: PROJECT_DIR } }).config;
}
const reached = (o) => [
  o.services?.gateway?.environment?.MINDSTONE_FIXTURE_OVERRIDE !== "1" && "the override didn't reach the config",
  PROJECT_OVERLAYS.length > 0 && !mounts(o.services?.sandbox).some((m) => m.target === "/workspace/project") && "the project overlay didn't reach the config",
];
try {
  const o = withOverride('services:\n  gateway:\n    environment:\n      MINDSTONE_FIXTURE_OVERRIDE: "1"\n');
  row("OV", "G1 holds with compose.override.yml and the project overlays", [...reached(o), ...checkG1(o)]);
  row("OV", "G7 holds with compose.override.yml and the project overlays", [...reached(o), ...checkG7(o).flatMap(([t, p]) => p.filter(Boolean).map((x) => `${t}: ${x}`))]);
} catch (error) {
  row("OV", "compose.yml, compose.override.yml, the overlay and the project overlays resolve", [error.message]);
}
try {
  const o = withOverride('services:\n  gateway:\n    environment:\n      MINDSTONE_FIXTURE_OVERRIDE: "1"\n    volumes:\n      - guard-socket:/run/mindstone-guard\n');
  const found = checkG1(o);
  row("G1N", "G1's check fails on an override that adds guard-socket to the gateway",
    [...reached(o), !mounts(o.services?.gateway).some((m) => isGuardSocket(o, m)) && "the fixture's mount isn't in the config",
      !(found.length > 0 && found.join(" ").includes("gateway")) && `the check passed it: ${show(found)}`]);
} catch (error) {
  row("G1N", "G1's check fails on an override that adds guard-socket to the gateway", [`the fixture didn't resolve: ${error.message}`]);
}
try {
  const o = withOverride([
    "services:",
    "  gateway:",
    "    environment:",
    '      MINDSTONE_FIXTURE_OVERRIDE: "1"',
    "  console:",
    "    volumes_from: [sandbox-guard]",
    "  mongodb:",
    '    pid: "service:sandbox-guard"',
    "  meilisearch:",
    '    ipc: "service:sandbox-manager"',
    "    volumes:",
    "      - /var/lib/docker:/host-docker:ro",
    "  ollama:",
    "    pid: host",
    "    volumes:",
    "      - alias:/alias",
    "volumes:",
    "  alias:",
    `    name: ${guardVolumeName(c)}`,
    "    external: true",
    "",
  ].join("\n"));
  const found = checkG9(o).join(" | ");
  const want = ["console has volumes_from", "mongodb has pid: service:", "meilisearch has ipc: service:", "ollama has pid: host", "meilisearch binds /var/lib/docker", "volume alias is named"];
  row("G9N", "G9's check fails on an override with each thing G9 forbids", [...reached(o), ...want.filter((w) => !found.includes(w)).map((w) => `not caught: ${w} (found: ${found})`)]);
} catch (error) {
  row("G9N", "G9's check fails on an override with each thing G9 forbids", [`the fixture didn't resolve: ${error.message}`]);
}

// ---- The images: the volume roots (text checks of the Dockerfiles' RUN lines) ---------------------------------------
// A named volume takes its first mounter's folder, owner and mode included, so each image that can mount a volume
// first makes its root with the owner the ruling names. 2.23: /run/mindstone-guard 65534 0711 (G5), the egress map
// 10402 (readable by the gateway and egress, uid 1000), the gateway's /run/mindstone-manager node 0750.
const gatewayImage = dirsMade("Dockerfile");
const egressImage = dirsMade("sandbox/egress/Dockerfile");
const owned = (d, users, mode) => [!d && "not made", d && !users.includes(d.owner) && `owner ${d.owner}`, d && mode !== undefined && modeOf(d) !== mode && `mode ${d.mode}`];
const mapRoot = (d) => [...owned(d, ["10402"]), d && d.group !== "10402" && `group ${d.group}`, d && (modeOf(d) & 0o005) !== 0o005 && `mode ${d.mode} (others can't read it)`, d && (modeOf(d) & 0o022) !== 0 && `mode ${d.mode} (group or others can write it)`];
const guardRoot = control.made.get("/run/mindstone-guard");
row("IMG", "the control image makes /run/mindstone-guard as 65534 with mode 0711", [...owned(guardRoot, ["65534"], 0o711), guardRoot && guardRoot.group !== "65534" && `group ${guardRoot.group}`]);
row("IMG", "the control image makes /run/mindstone-egress-map as 10402", mapRoot(control.made.get("/run/mindstone-egress-map")));
row("IMG", "the control image makes /run/mindstone-manager", control.made.has("/run/mindstone-manager") ? [] : ["not made"]);
const gwManager = gatewayImage.made.get("/run/mindstone-manager");
row("IMG", "the gateway image makes /run/mindstone-manager as node with mode 0750", [...owned(gwManager, ["node", "1000"], 0o750), gwManager && !["node", "1000"].includes(gwManager.group) && `group ${gwManager.group}`]);
row("IMG", "the gateway image makes /run/mindstone-egress-map as 10402", mapRoot(gatewayImage.made.get("/run/mindstone-egress-map")));
row("IMG", "the egress image makes /run/mindstone-egress-map as 10402", mapRoot(egressImage.made.get("/run/mindstone-egress-map")));

// ---- The gateway's entrypoint: the manager's token (text checks) -----------------------------------------------------
// The block the variable opens is found by its braces; the rows read only that block, and the variable appears nowhere
// else, so a write outside it (or one not guarded by it) fails. Every mode in the block is one of the two the ruling
// names, so a write or a chmod with any other mode fails. What the token really ends as is S5c's leg on an engine.
const ep = readFileSync(join(ROOT, "scripts/docker-gateway-entrypoint.sh"), "utf8");
const DECL = 'const managerTokenFile = (process.env.MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE || "").trim();';
const declAt = ep.indexOf(DECL);
const openAt = declAt < 0 ? -1 : ep.indexOf("if (managerTokenFile) {", declAt);
let block = "";
if (openAt >= 0) {
  let depth = 0;
  for (let i = ep.indexOf("{", openAt); i < ep.length; i += 1) {
    if (ep[i] === "{") depth += 1;
    else if (ep[i] === "}" && (depth -= 1) === 0) { block = ep.slice(openAt, i + 1); break; }
  }
}
const outside = declAt < 0 || !block ? ep : ep.slice(0, declAt) + ep.slice(declAt + DECL.length).replace(block, "");
row("ENTRY", "the entrypoint writes the manager's token only when MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE is set",
  [(declAt < 0 || ep.indexOf(DECL, declAt + 1) >= 0) && "the variable isn't read exactly once as the token file",
    !block && "no `if (managerTokenFile) {` block",
    block && !/^\s*$/.test(ep.slice(declAt + DECL.length, openAt)) && "the block doesn't follow the variable directly",
    outside.includes("managerTokenFile") && "managerTokenFile is used outside its block",
    !block.includes("writeAtomic(managerTokenFile, ") && "the block doesn't write the token"]);
const modes = [...block.matchAll(/0o[0-7]+/g)].map((m) => m[0]);
const written = /writeAtomic\(managerTokenFile,[^;]*,\s*(0o[0-7]+)\);/.exec(block)?.[1];
row("ENTRY", "the entrypoint writes the manager's token 0640 in a 0750 folder, group the gateway's gid",
  [written !== "0o640" && `written ${show(written)}`,
    !block.includes("fs.mkdirSync(tokenDir, { recursive: true, mode: 0o750 })") && "the folder isn't made 0750",
    !block.includes("const tokenDir = path.dirname(managerTokenFile);") && "the folder isn't the token file's",
    !block.includes("[[tokenDir, 0o750], [managerTokenFile, 0o640]]") && "the folder and the file aren't set to 0750 and 0640 on every start",
    !block.includes("fs.chmodSync(target, mode)") && "no chmod",
    !(block.includes("const gid = process.getgid();") && block.includes("fs.chownSync(target, -1, gid)")) && "the group isn't set to the gateway's gid",
    modes.some((m) => m !== "0o640" && m !== "0o750") && `other modes in the block: ${show(modes)}`]);

if (failed > 0) {
  console.log(`${failed} row(s) failed.`);
  process.exit(1);
}
console.log("PASS: the per-agent stack overlay keeps the guard's socket to the guard and the manager, the Docker socket to the guard, and the images and the entrypoint make what it mounts (#396 S5a)");
