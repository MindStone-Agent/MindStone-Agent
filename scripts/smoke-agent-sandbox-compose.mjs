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
// them (G1N, G9N, G9H), and each fixture row first checks the fixture reached the resolved config: a check that can't
// fail proves nothing. The config is read with every profile on, so a service under a profile is checked too. What
// reaches the engine is judged by path containment, not by path text (S2-2). LOAD runs the guard's and the manager's
// own config loaders (sandbox/control/*.mjs) on the resolved environments, so the names and paths the code reads are
// checked against the mounts, not only the file's text (S2-5). G11 (S5b) runs scripts/agent-sandbox-compose-rules.mjs's
// own CLI as install-stack.sh does ({"full":..., "base":...} on stdin: the stack with compose.override.yml, and without
// it): G11_OK and exit 0 on the overlay and on the overrides G9K allows (a G11_WARN line first for a port published on
// every address), G11_REFUSED lines naming each service and key and exit 1 on the hostile fixtures (G9K: an override
// changes only the allowed keys, and nothing of the guard or the manager) and on compose.yml alone, one fixed
// G11_UNREADABLE line and exit 2 on stdin that isn't that. The engine containment runs in G11 too, on the stack's own
// files as well (G9E: an engine path from .env).
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
// The rules the installer's G11 check runs (S5b), imported so there is one copy: G1, G9, G9K, the engine containment
// and their helpers.
import {
  GUARD, MANAGER, SOCKET_TARGET, checkG1, checkG9, checkG9K, engineReach, guardSocketMounts, guardVolumeName, holders, isGuardSocket,
  mounts, names, normPath, reachesEngine, same, services, show, sorted,
} from "./agent-sandbox-compose-rules.mjs";

const ROOT = process.cwd();
const DEPLOY = join(ROOT, "deploy/docker");
const BASE = join(DEPLOY, "compose.yml");
const OVERLAY = join(DEPLOY, "compose.agent-sandboxes.yml");
const PROJECT_OVERLAYS = ["compose.project.yml", "compose.project-caseless.yml"].map((f) => join(DEPLOY, f)).filter((f) => existsSync(f));
const WORK = mkdtempSync(join(tmpdir(), "mindstone-agent-sandbox-compose."));
process.on("exit", () => rmSync(WORK, { recursive: true, force: true }));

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

// globals: flags before the files (-p <name>). dir: the project directory (its .env is compose's), STACK by default.
function compose(files, args, { env = {}, drop = [], globals = [], dir = STACK } = {}) {
  const e = { ...HOST_ENV, ...FIXTURE, ...env };
  for (const k of drop) delete e[k];
  const r = spawnSync("docker", ["compose", ...globals, "--project-directory", dir, ...files.flatMap((f) => ["-f", f]), ...args], { env: e, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  if (r.error) throw new Error(`docker compose could not run: ${r.error.message}`);
  return { status: r.status, stdout: r.stdout ?? "", out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
}

// The resolved config. profiles "all": every profile the files define is on (so every service is in it); "none": the
// default, as `up` runs it.
function load(files, { profiles = "all", env = {}, globals = [] } = {}) {
  let list = "";
  if (profiles === "all") {
    const p = compose(files, ["config", "--profiles"], { env, globals });
    if (p.status !== 0) throw new Error(`config --profiles failed (exit ${p.status}): ${p.out.trim()}`);
    list = p.stdout.split("\n").map((s) => s.trim()).filter(Boolean).join(",");
  }
  const r = compose(files, ["config", "--format", "json"], { env: { ...env, COMPOSE_PROFILES: list }, globals });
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

// G1, G9, G9K and the engine containment (engineReach, reachesEngine: S2-2's rule, judged by path containment) are
// scripts/agent-sandbox-compose-rules.mjs's, imported above; the rows below only call them. The installer's G11 runs
// the same containment over every service's binds and bind-backed volumes, the stack's own files' included.
// G7's socket rule, statically: the set of services with a mount that reaches the engine is exactly the guard.
function checkDockerSocket(cfg) {
  const h = holders(cfg, (m) => reachesEngine(cfg, m));
  return same(h, [GUARD]) ? [] : [`mounted by ${show(h)}`];
}
const noNewPrivileges = (s) => (s?.security_opt ?? []).some((o) => /^no-new-privileges(?:[:=]true)?$/.test(o));
const hardened = (s) => [
  s.read_only !== true && "the root is writable",
  !same(s.cap_drop, ["ALL"]) && `cap_drop ${show(s.cap_drop)}`,
  s.cap_add?.length && `cap_add ${show(s.cap_add)}`,
  s.privileged && "privileged",
  !noNewPrivileges(s) && `security_opt ${show(s.security_opt)}`,
];

// G7, as [text, problems] rows, so the override run can check the same.
function checkG7(c) {
  const g = c.services?.[GUARD];
  if (!g) return [["the guard exists", ["no sandbox-guard service"]]];
  const env = g.environment ?? {};
  const target = guardSocketMounts(c, GUARD)[0]?.target;
  const sock = env.MINDSTONE_GUARD_SOCKET;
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
    ["the Docker socket is mounted only in sandbox-guard", checkDockerSocket(c)],
  ];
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

// Both exits drain stdout and stderr, then exit: process.exit() alone drops what is still queued for a piped stdout (the
// wrapper reads both through $(...)), which cut a long failing run off before its rows and its end line; an exit code
// alone would wait on any handle left open and hang instead of ending.
async function drainThenExit(code) {
  await new Promise((resolve) => process.stdout.write("", resolve));
  await new Promise((resolve) => process.stderr.write("", resolve));
  process.exit(code);
}

// ---- The overlay, resolved ----------------------------------------------------------------------------------------
let all;
let none;
try {
  all = load([BASE, OVERLAY]);
  none = load([BASE, OVERLAY], { profiles: "none" });
} catch (error) {
  console.log(`FAIL CONFIG compose.yml with compose.agent-sandboxes.yml resolves: ${error.message}`);
  await drainThenExit(1);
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
// S2-1: the guard's mounts, whole: the engine's socket (a long-form bind that never creates its host path, so a missing
// socket fails the start instead of becoming a folder) and its own socket folder; its only writable folder is a small
// /tmp. Compared as a sorted list of type:target, so an extra mount of any kind, or a missing one, fails.
const guardMounts = mounts(guard);
const socketBind = guardMounts.filter((m) => m.type === "bind");
row("G7", "the guard's mounts are exactly bind:/var/run/docker.sock and volume:/run/mindstone-guard, the bind never creates its host path, and its only tmpfs is /tmp:size=16m,mode=1777",
  [!same(sorted(guardMounts.map((m) => `${m.type}:${m.target}`)), ["bind:/var/run/docker.sock", "volume:/run/mindstone-guard"]) && `mounts ${show(guardMounts.map((m) => `${m.type}:${m.source}:${m.target}`))}`,
    !(socketBind.length === 1 && socketBind[0].source === SOCKET_TARGET && socketBind[0].bind?.create_host_path === false) && `the socket bind ${show(socketBind)} (source /var/run/docker.sock, bind.create_host_path false)`,
    guardMounts.filter((m) => m.type === "volume").some((m) => !isGuardSocket(c, m)) && "the volume mount isn't guard-socket",
    !same(guard.tmpfs, ["/tmp:size=16m,mode=1777"]) && `tmpfs ${show(guard.tmpfs)}`]);
// The guard's and the manager's own limits, exactly the overlay's numbers: compose writes mem_limit in bytes. A change
// of these numbers is a reviewed change of these rows.
const MIB = 1048576;
const limitsOf = (s) => ({ pids: Number(s.pids_limit), memory: Number(s.mem_limit), cpus: Number(s.cpus) });
row("G7", "the guard's limits are exactly pids 64, memory 128m and 0.5 CPUs",
  same(limitsOf(guard), { pids: 64, memory: 128 * MIB, cpus: 0.5 }) ? [] : [show({ pids_limit: guard.pids_limit, mem_limit: guard.mem_limit, cpus: guard.cpus })]);

// G8, the compose half. The gid 1000 is the gateway's (its image's node user), which owns the token 0640 (ENTRY below):
// the manager reads the token through it and mounts nothing else that group could reach (ruling 7).
const mv = mounts(manager);
const managerToken = mv.filter((m) => m.source === "manager-token");
row("G8", "the manager's user is exactly 10402:10402", manager.user === "10402:10402" ? [] : [`user ${show(manager.user)}`]);
row("G8", "the manager's groups are exactly the guard socket's gid and 1000",
  same(names(manager.group_add), [FIXTURE.MINDSTONE_GUARD_SOCKET_GID, "1000"]) ? [] : [`group_add ${show(manager.group_add)}`]);
row("G8", "the manager's root is read-only, with no capabilities and no new privileges", hardened(manager));
row("G8", "the manager mounts no Docker socket", mv.filter((m) => reachesEngine(c, m)).map((m) => `${m.source}:${m.target}`));
row("G8", "the manager is on sandbox-control only",
  [!same(names(manager.networks), ["sandbox-control"]) && `networks ${show(names(manager.networks))}`, manager.network_mode && `network_mode ${show(manager.network_mode)}`]);
row("G8", "the manager's mounts are exactly the guard-socket, manager-token and egress-networks volumes",
  [!same(sorted(mv.map((m) => `${m.type}:${m.source}`)), ["volume:egress-networks", "volume:guard-socket", "volume:manager-token"]) && `mounts ${show(mv.map((m) => `${m.type}:${m.source}:${m.target}`))}`,
    manager.tmpfs?.length && `tmpfs ${show(manager.tmpfs)}`]);
row("G8", "the manager mounts manager-token read-only", managerToken.length === 1 && managerToken[0].read_only === true ? [] : [show(managerToken)]);
row("G8", "the manager's limits are exactly pids 64, memory 256m and 0.5 CPUs",
  same(limitsOf(manager), { pids: 64, memory: 256 * MIB, cpus: 0.5 }) ? [] : [show({ pids_limit: manager.pids_limit, mem_limit: manager.mem_limit, cpus: manager.cpus })]);
// The manager sets no entrypoint or command, so it runs its image's own ENTRYPOINT; its image is the one the guard's
// service builds from Dockerfile.manager (never built or pulled on its own), whose ENTRYPOINT is node on the manager
// with code generation from strings off, and no CMD. Nothing in its environment is read by node as options or code.
const managerEntry = (() => { try { return JSON.parse(/^\s*ENTRYPOINT\s+(\[.*\])\s*$/m.exec(control.text)?.[1] ?? "null"); } catch { return "unparsed"; } })();
row("G8", "the manager runs the control image's entrypoint, node --disallow-code-generation-from-strings /app/control/manager.mjs, with no compose entrypoint or command",
  [manager.entrypoint != null && `entrypoint ${show(manager.entrypoint)}`,
    manager.command != null && `command ${show(manager.command)}`,
    (typeof manager.image !== "string" || manager.image !== guard.image) && `image ${show(manager.image)}, the guard's ${show(guard.image)}`,
    manager.build && `the manager has its own build ${show(manager.build)}`,
    manager.pull_policy !== "never" && `pull_policy ${show(manager.pull_policy)}`,
    guard.build?.dockerfile !== "sandbox/control/Dockerfile.manager" && `the guard builds ${show(guard.build?.dockerfile)}`,
    !same(managerEntry, ["node", "--disallow-code-generation-from-strings", "/app/control/manager.mjs"]) && `the image's ENTRYPOINT ${show(managerEntry)}`,
    /^\s*CMD\b/im.test(control.text.split("\n").filter((l) => !/^\s*#/.test(l)).join("\n")) && "the image has a CMD"]);
row("G8", "the manager's environment has no NODE_OPTIONS or NODE_UNIQUE_ID, and it reads no env file",
  [...["NODE_OPTIONS", "NODE_UNIQUE_ID"].filter((k) => k in (manager.environment ?? {})).map((k) => `${k} is set`), manager.env_file?.length && `env_file ${show(manager.env_file)}`]);

row("G9", "no volumes_from, pid/ipc/network_mode service: or container:, host namespace, privileged, devices or cap_add, mount or volume that reaches the engine but the guard's socket bind, or other volume named <project>_guard-socket", [...checkG9(c), ...engineReach(c)]);

function checkG12(cfg) {
  const gv = cfg.volumes?.["guard-socket"];
  return gv ? (Object.keys(gv.labels ?? {}).length === 0 ? [] : [`labels ${show(gv.labels)}`]) : ["no guard-socket volume"];
}
row("G12", "the guard-socket volume has no labels", checkG12(c));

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

const onControl = (cfg) => sorted(services(cfg).filter(([, s]) => names(s.networks).includes("sandbox-control")).map(([n]) => n));
const checkNetInternal = (cfg) => (cfg.networks?.["sandbox-control"]?.internal === true ? [] : [show(cfg.networks?.["sandbox-control"])]);
const checkNetMembers = (cfg) => (same(onControl(cfg), ["gateway", MANAGER]) ? [] : [show(onControl(cfg))]);
row("NET", "sandbox-control is internal", checkNetInternal(c));
row("NET", "only the gateway and the manager are on sandbox-control", checkNetMembers(c));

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

// ---- LOAD (S2-5): the guard's and the manager's own config loaders on the environments compose resolves -------------
// The rows above read the file; these run the code that reads the environment at start (each main() calls
// loadGuardConfig or loadManagerConfig with process.env), so a variable the code doesn't read by that name, a value it
// refuses, a path outside the mount it must be in, or a project name that isn't the stack's fails here, not on a host.
// A path is in a mount when it is below the mount's target, already normal (no //, . or ..).
const inMount = (p, target) => typeof p === "string" && typeof target === "string" && target.startsWith("/") && p.startsWith(`${target}/`) && normPath(p) === p && !p.split("/").includes("..");
let loadGuardConfig;
let loadManagerConfig;
try {
  ({ loadGuardConfig } = await import(pathToFileURL(join(ROOT, "sandbox/control/guard.mjs")).href));
  ({ loadManagerConfig } = await import(pathToFileURL(join(ROOT, "sandbox/control/manager.mjs")).href));
} catch (error) {
  row("LOAD", "sandbox/control/guard.mjs and sandbox/control/manager.mjs load", [error.message]);
}
if (typeof loadGuardConfig === "function" && typeof loadManagerConfig === "function") {
  const g = loadGuardConfig({ ...(guard.environment ?? {}) });
  const m = loadManagerConfig({ ...(manager.environment ?? {}) });
  row("LOAD", "the guard's and the manager's own config loaders read the resolved environments with no problems",
    [g.problems.length > 0 && `the guard's: ${g.problems.join(", ")}`, m.problems.length > 0 && `the manager's: ${m.problems.join(", ")}`]);
  row("LOAD", "the guard's project (MINDSTONE_COMPOSE_PROJECT) is the config's name",
    typeof c.name === "string" && g.config.project === c.name ? [] : [`project ${show(g.config.project)}, name ${show(c.name)}`]);
  const binds = mounts(guard).filter((mt) => mt.type === "bind");
  row("LOAD", "the guard's engine socket path is its socket bind's target",
    binds.length === 1 && g.config.engineSocket === binds[0].target ? [] : [`engineSocket ${show(g.config.engineSocket)}, binds ${show(binds)}`]);
  const guardDir = guardSocketMounts(c, GUARD)[0]?.target;
  row("LOAD", "the guard's listen socket is in its guard-socket mount",
    inMount(g.config.listenSocket, guardDir) ? [] : [`listenSocket ${show(g.config.listenSocket)}, mount ${show(guardDir)}`]);
  const managerDir = guardSocketMounts(c, MANAGER)[0]?.target;
  const tokenDir = at(manager, "manager-token")[0]?.target;
  const mapDir = at(manager, "egress-networks")[0]?.target;
  const rel = (p, dir) => (inMount(p, dir) ? p.slice(dir.length) : undefined);
  row("LOAD", "the manager's guard socket, token file and network map are each in its mount of that volume, and the socket is the guard's",
    [!inMount(m.config.guardSocket, managerDir) && `guardSocket ${show(m.config.guardSocket)}, guard-socket mount ${show(managerDir)}`,
      rel(m.config.guardSocket, managerDir) !== rel(g.config.listenSocket, guardDir) && `the manager's socket ${show(m.config.guardSocket)} isn't the guard's ${show(g.config.listenSocket)} in the same volume`,
      !inMount(m.config.tokenFile, tokenDir) && `tokenFile ${show(m.config.tokenFile)}, manager-token mount ${show(tokenDir)}`,
      !inMount(m.config.networkMap, mapDir) && `networkMap ${show(m.config.networkMap)}, egress-networks mount ${show(mapDir)}`]);
  // Another project name: compose.yml names the stack mindstone-stack, and -p overrides it (as COMPOSE_PROJECT_NAME
  // does). The guard labels and names sandboxes by MINDSTONE_COMPOSE_PROJECT, so it must follow the name compose uses.
  const OTHER = "othername";
  try {
    const o = load([BASE, OVERLAY], { globals: ["-p", OTHER] }).config;
    const og = loadGuardConfig({ ...(o.services?.[GUARD]?.environment ?? {}) });
    row("LOAD", `with -p ${OTHER}, the guard's project follows the config's name`,
      [o.name !== OTHER && `name ${show(o.name)} (the -p didn't reach the config)`, og.config.project !== OTHER && `project ${show(og.config.project)}`, og.problems.length > 0 && `problems ${og.problems.join(", ")}`]);
  } catch (error) {
    row("LOAD", `with -p ${OTHER}, the guard's project follows the config's name`, [`the config didn't resolve: ${error.message}`]);
  }
}

// ---- compose.yml alone: today's shared-sandbox stack keeps today's rule ---------------------------------------------
try {
  const b = load([BASE]).config;
  const sock = holders(b, (m) => reachesEngine(b, m));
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
// header gives and install-stack.sh's dc() uses: the project folder's binds last). The base is the same files without
// the override, as G11 reads it (dc() with DC_NO_OVERRIDE): G9K compares an override's stack with it.
const PROJECT_ENV = { MINDSTONE_PROJECT_DIR: PROJECT_DIR };
function withOverride(yaml) {
  const d = mkdtempSync(join(WORK, "override."));
  const f = join(d, "compose.override.yml");
  writeFileSync(f, yaml);
  return load([BASE, f, OVERLAY, ...PROJECT_OVERLAYS], { env: PROJECT_ENV }).config;
}
let baseCache;
const baseConfig = () => (baseCache ??= load([BASE, OVERLAY, ...PROJECT_OVERLAYS], { env: PROJECT_ENV }).config);
// Every fixture's first lines: the gateway's marker variable, which shows the override reached the config. Not a
// MINDSTONE_ name: G9K keeps those to the installer and .env.
const MARK = ["services:", "  gateway:", "    environment:", '      SMOKE_FIXTURE_OVERRIDE: "1"'];
const reached = (o) => [
  o.services?.gateway?.environment?.SMOKE_FIXTURE_OVERRIDE !== "1" && "the override didn't reach the config",
  PROJECT_OVERLAYS.length > 0 && !mounts(o.services?.sandbox).some((m) => m.target === "/workspace/project") && "the project overlay didn't reach the config",
];
try {
  const o = withOverride([...MARK, ""].join("\n"));
  row("OV", "G1 holds with compose.override.yml and the project overlays", [...reached(o), ...checkG1(o)]);
  row("OV", "G7 holds with compose.override.yml and the project overlays", [...reached(o), ...checkG7(o).flatMap(([t, p]) => p.filter(Boolean).map((x) => `${t}: ${x}`))]);
  row("OV", "G12 holds with compose.override.yml and the project overlays", [...reached(o), ...checkG12(o)]);
  row("OV", "NET holds with compose.override.yml and the project overlays", [...reached(o), ...checkNetInternal(o), ...checkNetMembers(o)]);
} catch (error) {
  row("OV", "compose.yml, compose.override.yml, the overlay and the project overlays resolve", [error.message]);
}
let hostileG1;
try {
  const o = withOverride([...MARK, "    volumes:", "      - guard-socket:/run/mindstone-guard", ""].join("\n"));
  hostileG1 = o;
  const found = checkG1(o);
  row("G1N", "G1's check fails on an override that adds guard-socket to the gateway",
    [...reached(o), !mounts(o.services?.gateway).some((m) => isGuardSocket(o, m)) && "the fixture's mount isn't in the config",
      !(found.length > 0 && found.join(" ").includes("gateway")) && `the check passed it: ${show(found)}`]);
} catch (error) {
  row("G1N", "G1's check fails on an override that adds guard-socket to the gateway", [`the fixture didn't resolve: ${error.message}`]);
}
// G9K's problems name the service and the key: "<service>'s <key> differs from the stack without compose.override.yml".
const DIFF = "differs from the stack without compose.override.yml";
// G9N: each thing G9 forbids, and a bind of the engine's data folder, which the engine containment refuses and G9K
// refuses as a key the override changes.
try {
  const o = withOverride([
    ...MARK,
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
  const found = [...checkG9(o), ...engineReach(o), ...checkG9K(o, baseConfig())].join(" | ");
  const want = ["console has volumes_from", "mongodb has pid: service:", "meilisearch has ipc: service:", "ollama has pid: host", "volume alias is named",
    "meilisearch binds /var/lib/docker", `meilisearch's volumes ${DIFF}`, `console's volumes_from ${DIFF}`, `the top-level volume alias, which compose.override.yml adds, isn't`];
  row("G9N", "G9's, G9K's and the engine containment's checks fail on an override with each thing they forbid", [...reached(o), ...want.filter((w) => !found.includes(w)).map((w) => `not caught: ${w} (found: ${found})`)]);
} catch (error) {
  row("G9N", "G9's, G9K's and the engine containment's checks fail on an override with each thing they forbid", [`the fixture didn't resolve: ${error.message}`]);
}
// G9H (S2-2): the host's paths and the host's privileges. None of these spells docker.sock or /var/lib/docker: /var/run
// and / contain the engine's socket, a local volume bound to /run contains /run/docker.sock. G9K refuses each as a key
// the override changes (or a key a new service can't have), G9 the privileges, devices, cap_add and network_mode host,
// and the engine containment each bind that reaches the engine.
let hostileG9H;
const HOSTILE = "console binds /var/run; mongodb binds /; meilisearch mounts volume hostrun, a bind of /run; ollama binds /run/containerd; hostile is privileged, has devices, has cap_add, has network_mode: host";
const G9H_SETTINGS = ["hostile is privileged", "hostile has devices", "hostile has cap_add", "hostile has network_mode: host"];
const G9H_KEYS = [`console's volumes ${DIFF}`, `mongodb's volumes ${DIFF}`, `meilisearch's volumes ${DIFF}`, `ollama's volumes ${DIFF}`,
  "the top-level volume hostrun, which compose.override.yml adds, isn't a plain named volume", "hostile, a service compose.override.yml adds, has privileged",
  "hostile, a service compose.override.yml adds, has network_mode"];
const G9H_ENGINE = ["console binds /var/run", "mongodb binds /", "meilisearch mounts volume hostrun", "ollama binds /run/containerd"];
try {
  const o = withOverride([
    ...MARK,
    "  console:",
    "    volumes:",
    "      - /var/run:/host-run:ro",
    "  mongodb:",
    "    volumes:",
    "      - /:/host",
    "  meilisearch:",
    "    volumes:",
    "      - hostrun:/host-run-volume",
    "  ollama:",
    "    volumes:",
    "      - /run/containerd:/host-containerd",
    "  hostile:",
    "    image: busybox:1.36.1",
    "    privileged: true",
    "    network_mode: host",
    "    cap_add: [SYS_ADMIN]",
    "    devices:",
    '      - "/dev/kmsg:/dev/kmsg"',
    "volumes:",
    "  hostrun:",
    "    driver: local",
    "    driver_opts:",
    "      type: none",
    "      o: bind",
    "      device: /run",
    "",
  ].join("\n"));
  const here = [
    !mounts(o.services?.console).some((m) => m.type === "bind" && m.source === "/var/run" && m.target === "/host-run") && "console's /var/run bind",
    !mounts(o.services?.mongodb).some((m) => m.type === "bind" && m.source === "/" && m.target === "/host") && "mongodb's / bind",
    !mounts(o.services?.meilisearch).some((m) => m.type === "volume" && m.source === "hostrun") && "meilisearch's hostrun mount",
    !mounts(o.services?.ollama).some((m) => m.type === "bind" && m.source === "/run/containerd" && m.target === "/host-containerd") && "ollama's /run/containerd bind",
    o.volumes?.hostrun?.driver_opts?.device !== "/run" && "the hostrun volume's device",
    o.services?.hostile?.privileged !== true && "hostile's privileged",
    o.services?.hostile?.network_mode !== "host" && "hostile's network_mode",
  ].filter(Boolean).map((x) => `the fixture's ${x} isn't in the config`);
  hostileG9H = { config: o, problems: here };
  const found = [...checkG9(o), ...engineReach(o), ...checkG9K(o, baseConfig())];
  const caught = (w) => found.some((f) => f === w || f.startsWith(`${w} `) || f.startsWith(`${w},`));
  const socketHolders = holders(o, (m) => reachesEngine(o, m));
  row("G9H", `G9's, G9K's and the engine containment's checks fail on an override with each host reach: ${HOSTILE}`,
    [...reached(o), ...here, ...[...G9H_KEYS, ...G9H_SETTINGS, ...G9H_ENGINE].filter((w) => !caught(w)).map((w) => `not caught: ${w} (found: ${found.join(" | ")})`),
      ...["console", "meilisearch", "mongodb", "ollama"].filter((n) => !socketHolders.includes(n)).map((n) => `the static socket rule's holders leave out ${n}: ${show(socketHolders)}`)]);
} catch (error) {
  row("G9H", `G9's, G9K's and the engine containment's checks fail on an override with each host reach: ${HOSTILE}`, [`the fixture didn't resolve: ${error.message}`]);
}

// ---- G11 (S5b): the rules module as the installer runs it ------------------------------------------------------------
// install-stack.sh's G11 check resolves the stack twice, as `docker compose config --format json --no-env-resolution`
// prints it with every profile on (FULL with compose.override.yml, BASE without it), pipes {"full":FULL,"base":BASE}
// into `node scripts/agent-sandbox-compose-rules.mjs`, and builds and starts the stack only on exit 0 with a G11_OK
// line. These rows run the module's own CLI the same way (stdin only, no arguments): G11_OK and 0 on the real overlay's
// config and on the overrides G9K allows (G11_WARN lines before it for a port published on every address); one
// G11_REFUSED line per problem, naming its service and key, and 1 on the hostile fixtures and on compose.yml alone; one
// fixed G11_UNREADABLE line and 2 on stdin that isn't {full, base}. No line is ever G11_OK next to a refusal.
const RULES = join(ROOT, "scripts/agent-sandbox-compose-rules.mjs");
function rules(input) {
  const r = spawnSync(process.execPath, [RULES], { input, encoding: "utf8", env: { PATH: process.env.PATH ?? "" }, timeout: 60_000 });
  const lines = (r.stdout ?? "").split("\n").filter((l) => l !== "");
  return { status: r.status, lines, shown: `exit ${r.status}: ${show(lines).slice(0, 900)}${r.stderr ? ` (stderr ${show(r.stderr.slice(0, 200))})` : ""}` };
}
// The installer's pipe: compose's two outputs, as they are, in one object (install-stack.sh's printf).
const pair = (full, base) => `{"full":${full},"base":${base}}\n`;
// The installer's read: every profile the files define on, env files not resolved. dir: the project directory.
function installerConfig(files, env = {}, dir = STACK) {
  const p = compose(files, ["config", "--profiles"], { env, dir });
  if (p.status !== 0) throw new Error(`config --profiles failed (exit ${p.status}): ${p.out.trim()}`);
  const list = p.stdout.split("\n").map((s) => s.trim()).filter(Boolean).join(",");
  const r = compose(files, ["config", "--format", "json", "--no-env-resolution"], { env: { ...env, COMPOSE_PROFILES: list }, dir });
  if (r.status !== 0) throw new Error(`config --no-env-resolution failed (exit ${r.status}): ${r.out.trim()}`);
  return r.stdout;
}
const refusedOnly = (r) => r.status === 1 && r.lines.length > 0 && r.lines.every((l) => l.startsWith("G11_REFUSED ")) ? [] : [`not exit 1 with only G11_REFUSED lines: ${r.shown}`];
const G9_LINE = "G11_REFUSED G9, nothing else reaches the engine, the host or the guard's and the manager's namespaces: ";
const K_LINE = "G11_REFUSED G9K, an override changes only the allowed keys: ";
const hasLine = (r, w) => r.lines.some((l) => l === w || l.startsWith(`${w} `) || l.startsWith(`${w},`));
try {
  const text = installerConfig([BASE, OVERLAY]);
  const r = rules(pair(text, text));
  row("G11", "the rules module's CLI prints G11_OK and exits 0 on the overlay's config, read as the installer reads it", r.status === 0 && same(r.lines, ["G11_OK"]) ? [] : [r.shown]);
} catch (error) {
  row("G11", "the rules module's CLI prints G11_OK and exits 0 on the overlay's config, read as the installer reads it", [`the config didn't resolve: ${error.message}`]);
}
{
  let r;
  try { r = hostileG9H ? rules(JSON.stringify({ full: hostileG9H.config, base: baseConfig() })) : undefined; } catch { r = undefined; }
  row("G11", "the rules module's CLI refuses the G9H fixture, naming each problem's service, and exits 1",
    !r ? ["the G9H fixture or the base didn't resolve"] : [...hostileG9H.problems, ...refusedOnly(r),
      ...G9H_SETTINGS.filter((w) => !hasLine(r, `${G9_LINE}${w}`)).map((w) => `no G9 line for ${w}`),
      ...G9H_ENGINE.filter((w) => !hasLine(r, `${G9_LINE}${w}`)).map((w) => `no engine containment line for ${w}`),
      ...G9H_KEYS.filter((w) => !hasLine(r, `${K_LINE}${w}`)).map((w) => `no G9K line for ${w}`)]);
}
{
  let r;
  try { r = hostileG1 ? rules(JSON.stringify({ full: hostileG1, base: baseConfig() })) : undefined; } catch { r = undefined; }
  row("G11", "the rules module's CLI refuses an override that gives the gateway guard-socket, naming the gateway, and exits 1",
    !r ? ["the G1N fixture or the base didn't resolve"] : [...refusedOnly(r),
      !r.lines.includes('G11_REFUSED G1, only sandbox-guard and sandbox-manager mount the guard-socket volume: it is mounted by ["gateway","sandbox-guard","sandbox-manager"]') && "no G1 line naming the gateway"]);
}
try {
  const b = load([BASE]).config;
  const r = rules(JSON.stringify({ full: b, base: b }));
  row("G11", "the rules module's CLI refuses compose.yml alone, saying there is no sandbox-guard and no sandbox-manager service, and exits 1",
    [...refusedOnly(r), ...[GUARD, MANAGER].filter((s) => !r.lines.includes(`G11_REFUSED the stack: there is no ${s} service (compose.agent-sandboxes.yml isn't among the files)`)).map((s) => `no line for ${s}`)]);
} catch (error) {
  row("G11", "the rules module's CLI refuses compose.yml alone, saying there is no sandbox-guard and no sandbox-manager service, and exits 1", [`compose.yml alone didn't resolve: ${error.message}`]);
}

// ---- G9K (the key allowlist): each override read as the installer reads it, through the CLI --------------------------
// Each fixture is MARK plus its lines, as compose.override.yml between compose.yml and the overlay, with the project
// overlays; FULL and BASE are read as install-stack.sh reads them (installerConfig: --no-env-resolution, every profile
// on), and piped to the CLI. PRESENT says what must have reached the resolved config (a check that can't fail proves
// nothing); WANT, the lines (each a prefix of a line, up to a space or a comma). An env file a fixture names, and one
// the .env fixture reads, are in the stack's folder.
writeFileSync(join(STACK, "extra.env"), "SMOKE_EXTRA=1\n");
let installerBaseCache;
const installerBase = () => (installerBaseCache ??= installerConfig([BASE, OVERLAY, ...PROJECT_OVERLAYS], PROJECT_ENV));
function overrideRun(lines) {
  const d = mkdtempSync(join(WORK, "override."));
  const f = join(d, "compose.override.yml");
  writeFileSync(f, [...MARK, ...lines, ""].join("\n"));
  const full = installerConfig([BASE, f, OVERLAY, ...PROJECT_OVERLAYS], PROJECT_ENV);
  return { o: JSON.parse(full), r: rules(pair(full, installerBase())) };
}
function refusedRow(id, text, lines, present, want) {
  try {
    const { o, r } = overrideRun(lines);
    row(id, text, [...reached(o), ...present(o).filter(Boolean).map((x) => `the fixture's ${x} isn't in the config`), ...refusedOnly(r),
      ...want.filter((w) => !hasLine(r, w)).map((w) => `no line ${show(w)} (${r.shown})`)]);
  } catch (error) {
    row(id, text, [`the fixture didn't resolve: ${error.message}`]);
  }
}
// An override G9K allows: exit 0 and exactly these lines (G11_WARN lines, then G11_OK).
function allowedRow(id, text, lines, present, want) {
  try {
    const { o, r } = overrideRun(lines);
    row(id, text, [...reached(o), ...present(o).filter(Boolean).map((x) => `the fixture's ${x} isn't in the config`),
      !(r.status === 0 && same(r.lines, want)) && `not exit 0 with exactly ${show(want)}: ${r.shown}`]);
  } catch (error) {
    row(id, text, [`the fixture didn't resolve: ${error.message}`]);
  }
}
const kKey = (svc, key) => `${K_LINE}${svc}'s ${key} ${DIFF}`;
const kAdded = (kind, key) => `${K_LINE}the top-level ${kind} ${key}, which compose.override.yml adds, isn't`;
const mountsOn = (o, svc, source) => mounts(o.services?.[svc]).some((m) => m.source === source);
const envOf = (o, svc) => o.services?.[svc]?.environment ?? {};
const OTHER_VOLUME = `${c.name}_gateway-runtime`;

// Round 2's four bypass classes.
refusedRow("G9K", "G11 refuses a new top-level volume on a raw disk (driver local, type ext4, device /dev/sda1) mounted into the console, by G9K, naming the console's volumes and the volume",
  ["  console:", "    volumes:", "      - rawdisk:/rawdisk", "volumes:", "  rawdisk:", "    driver: local", "    driver_opts:", "      type: ext4", "      device: /dev/sda1"],
  (o) => [o.volumes?.rawdisk?.driver_opts?.device !== "/dev/sda1" && "rawdisk's device", !mountsOn(o, "console", "rawdisk") && "console's rawdisk mount"],
  [kKey("console", "volumes"), kAdded("volume", "rawdisk")]);
refusedRow("G9K", "G11 refuses a new top-level overlay volume (lowerdir=/) mounted into the console, by G9K, naming the console's volumes and the volume",
  ["  console:", "    volumes:", "      - ovl:/ovl", "volumes:", "  ovl:", "    driver: local", "    driver_opts:", "      type: overlay", '      o: "lowerdir=/,upperdir=/u,workdir=/w"', "      device: overlay"],
  (o) => [o.volumes?.ovl?.driver_opts?.type !== "overlay" && "ovl's type", !mountsOn(o, "console", "ovl") && "console's ovl mount"],
  [kKey("console", "volumes"), kAdded("volume", "ovl")]);
refusedRow("G9K", `G11 refuses a new external top-level volume named ${OTHER_VOLUME} (another of the stack's volumes) mounted into the console, by G9K, naming the console's volumes and the volume`,
  ["  console:", "    volumes:", "      - ext:/ext", "volumes:", "  ext:", "    external: true", `    name: ${OTHER_VOLUME}`],
  (o) => [o.volumes?.ext?.external !== true && "ext's external", !mountsOn(o, "console", "ext") && "console's ext mount"],
  [kKey("console", "volumes"), kAdded("volume", "ext")]);
// The overlay comes after compose.override.yml (dc()'s order), so a value the overlay sets itself (the guard's
// entrypoint, the manager's user, the gateway's MINDSTONE_SANDBOX_MANAGER_URL, the shared sandbox's profiles) never
// reaches the resolved config from an override: the overlay's wins. These rows change what it doesn't set: the guard's
// command (what its entrypoint runs with) and the manager's groups (root's, 0, added to its list).
refusedRow("G9K", "G11 refuses an override that gives the guard a command, by G9K, naming sandbox-guard's command",
  ["  sandbox-guard:", '    command: ["/tmp/other.mjs"]'],
  (o) => [!same(o.services?.[GUARD]?.command, ["/tmp/other.mjs"]) && "the guard's command"],
  [kKey(GUARD, "command")]);
refusedRow("G9K", "G11 refuses an override that adds root's group (0) to the manager's groups, by G9K, naming sandbox-manager's group_add",
  ["  sandbox-manager:", '    group_add: ["0"]'],
  (o) => [!names(o.services?.[MANAGER]?.group_add).includes("0") && "the manager's group 0"],
  [kKey(MANAGER, "group_add")]);
refusedRow("G9K", "G11 refuses an override that gives the guard NODE_OPTIONS, by G9K, naming sandbox-guard's environment",
  ["  sandbox-guard:", "    environment:", "      NODE_OPTIONS: --require=/tmp/preload.js"],
  (o) => [envOf(o, GUARD).NODE_OPTIONS === undefined && "the guard's NODE_OPTIONS"],
  [kKey(GUARD, "environment")]);
// !override replaces the gateway's build whole: compose refuses dockerfile next to dockerfile_inline.
refusedRow("G9K", "G11 refuses an override that builds the gateway from dockerfile_inline, by G9K, naming the gateway's build",
  ["    build: !override", "      context: .", '      dockerfile_inline: "FROM busybox:1.36.1"'],
  (o) => [typeof o.services?.gateway?.build?.dockerfile_inline !== "string" && "the gateway's dockerfile_inline"],
  [kKey("gateway", "build")]);
refusedRow("G9K", "G11 refuses an override that gives egress's build an ssh agent (build.ssh), by G9K, naming egress's build",
  ["  egress:", "    build:", "      ssh: [default]"],
  (o) => [!o.services?.egress?.build?.ssh && "egress's build.ssh"],
  [kKey("egress", "build")]);
refusedRow("G9K", "G11 refuses an override that builds the console on the host's network (build.network: host), by G9K, naming the console's build",
  ["  console:", "    build:", "      network: host"],
  (o) => [o.services?.console?.build?.network !== "host" && "the console's build.network"],
  [kKey("console", "build")]);
// On the test host, compose 5.0.2 with engine 29.2.1 refused to start such a container ("network-scoped aliases are
// only supported for user-defined networks"); G9K refuses it at config time, whatever the engine does.
refusedRow("G9K", "G11 refuses an override that puts the console on an external network named host, by G9K, naming the console's networks and the network",
  ["  console:", "    networks: [hostnet]", "networks:", "  hostnet:", "    external: true", "    name: host"],
  (o) => [!names(o.services?.console?.networks).includes("hostnet") && "the console's hostnet", o.networks?.hostnet?.name !== "host" && "hostnet's name"],
  [kKey("console", "networks"), kAdded("network", "hostnet")]);
refusedRow("G9K", "G11 refuses an override that gives the console security_opt label=disable, by G9K, naming the console's security_opt",
  ["  console:", '    security_opt: ["label=disable"]'],
  (o) => [!(o.services?.console?.security_opt ?? []).includes("label=disable") && "the console's label=disable"],
  [kKey("console", "security_opt")]);
refusedRow("G9K", "G11 refuses an override that gives the console security_opt seccomp=/tmp/allow.json, by G9K, naming the console's security_opt",
  ["  console:", '    security_opt: ["seccomp=/tmp/allow.json"]'],
  (o) => [!(o.services?.console?.security_opt ?? []).some((x) => String(x).startsWith("seccomp=")) && "the console's seccomp profile"],
  [kKey("console", "security_opt")]);
// Round 2's other classes.
refusedRow("G9K", "G11 refuses an override that gives the console gpus: all, by G9K, naming the console's gpus",
  ["  console:", "    gpus: all"],
  (o) => [!o.services?.console?.gpus && "the console's gpus"],
  [kKey("console", "gpus")]);
refusedRow("G9K", "G11 refuses an override that gives the console runtime: runc, by G9K, naming the console's runtime",
  ["  console:", "    runtime: runc"],
  (o) => [o.services?.console?.runtime !== "runc" && "the console's runtime"],
  [kKey("console", "runtime")]);
refusedRow("G9K", "G11 refuses an override that adds an env_file to the console, by G9K, naming the console's env_file",
  ["  console:", "    env_file: [extra.env]"],
  (o) => [!show(o.services?.console?.env_file ?? "").includes("extra.env") && "the console's extra.env"],
  [kKey("console", "env_file")]);
refusedRow("G9K", "G11 refuses an override that labels the console com.mindstone.stack.role: gateway, by G9K, naming the label",
  ["  console:", "    labels:", "      com.mindstone.stack.role: gateway"],
  (o) => [o.services?.console?.labels?.["com.mindstone.stack.role"] !== "gateway" && "the console's label"],
  [`${K_LINE}console's label com.mindstone.stack.role ${DIFF}`]);
refusedRow("G9K", "G11 refuses an override that mounts manager-token into the console, by G9K, naming the console's volumes",
  ["  console:", "    volumes:", "      - manager-token:/steal"],
  (o) => [!mountsOn(o, "console", "manager-token") && "the console's manager-token mount"],
  [kKey("console", "volumes")]);
// !reset empties ollama's profiles (a plain [] is merged into the list), which would start it with up whatever
// --with-ollama says. (The shared sandbox's profile is the overlay's, after the override: an override can't take it.)
refusedRow("G9K", "G11 refuses an override that takes ollama's profile away (profiles: !reset []), by G9K, naming ollama's profiles",
  ["  ollama:", "    profiles: !reset []"],
  (o) => [(o.services?.ollama?.profiles ?? []).length > 0 && "ollama's emptied profiles"],
  [kKey("ollama", "profiles")]);
// The environment's condition.
refusedRow("G9K", "G11 refuses an override that changes the gateway's MINDSTONE_SANDBOX_URL, by G9K, naming the variable",
  ["      MINDSTONE_SANDBOX_URL: http://elsewhere:8080"],
  (o) => [envOf(o, "gateway").MINDSTONE_SANDBOX_URL !== "http://elsewhere:8080" && "the gateway's MINDSTONE_SANDBOX_URL"],
  [`${K_LINE}gateway's environment MINDSTONE_SANDBOX_URL ${DIFF}`]);
refusedRow("G9K", "G11 refuses an override that gives the console LD_PRELOAD, by G9K, naming the variable",
  ["  console:", "    environment:", "      LD_PRELOAD: /tmp/preload.so"],
  (o) => [envOf(o, "console").LD_PRELOAD !== "/tmp/preload.so" && "the console's LD_PRELOAD"],
  [`${K_LINE}console's environment LD_PRELOAD ${DIFF}`]);
// What G9K allows.
const HARMLESS_TEXT = "G11 passes, with no warning, an override with an environment variable, a port on 127.0.0.1, a label, restart and mem_limit on the console";
allowedRow("G9K", HARMLESS_TEXT,
  ["  console:", "    environment:", '      SMOKE_HARMLESS: "1"', "    ports:", '      - "127.0.0.1:18080:3080"', "    labels:", "      com.example.harmless: fixture",
    "    restart: always", "    mem_limit: 2g"],
  (o) => [envOf(o, "console").SMOKE_HARMLESS !== "1" && "the console's variable", o.services?.console?.labels?.["com.example.harmless"] !== "fixture" && "the console's label",
    !(o.services?.console?.ports ?? []).some((p) => String(p.published) === "18080" && p.host_ip === "127.0.0.1") && "the console's port on 127.0.0.1",
    o.services?.console?.restart !== "always" && "the console's restart"],
  ["G11_OK"]);
const WARN_0 = "G11_WARN compose.override.yml publishes console's port 18081 on every address (0.0.0.0): anyone who can reach this machine can reach it";
allowedRow("G9K", "G11 passes an override that publishes the console's port on 0.0.0.0, with a G11_WARN line first",
  ["  console:", "    ports:", '      - "0.0.0.0:18081:3080"'],
  (o) => [!(o.services?.console?.ports ?? []).some((p) => String(p.published) === "18081") && "the console's port 18081"],
  [WARN_0, "G11_OK"]);
allowedRow("G9K", "G11 passes an override that adds a service with an image, a command and a new plain named volume",
  ["  worker:", "    image: busybox:1.36.1", '    command: ["sleep", "infinity"]', "    volumes:", "      - workdata:/data", "volumes:", "  workdata: {}"],
  (o) => [o.services?.worker?.image !== "busybox:1.36.1" && "the worker service", !o.volumes?.workdata && "the workdata volume"],
  ["G11_OK"]);
refusedRow("G9K", "G11 refuses an override that adds a service with a bind, by G9K, naming the service and the bind",
  ["  worker:", "    image: busybox:1.36.1", "    volumes:", "      - ./data:/data"],
  (o) => [!mounts(o.services?.worker).some((m) => m.type === "bind") && "the worker's bind"],
  [`${K_LINE}worker, a service compose.override.yml adds, mounts bind`]);
refusedRow("G9K", "G11 refuses an override that adds a service on sandbox-control, by G9K, naming the service and the network",
  ["  worker:", "    image: busybox:1.36.1", "    networks: [sandbox-control]"],
  (o) => [!names(o.services?.worker?.networks).includes("sandbox-control") && "the worker's network"],
  [`${K_LINE}worker, a service compose.override.yml adds, is on the network sandbox-control,`]);
// The GPU exception, on ollama only.
const gpu = (driver, extra = []) => ["    deploy:", "      resources:", "        reservations:", "          devices:", `            - driver: ${driver}`, "              count: 1", "              capabilities: [gpu]", ...extra];
const devicesOf = (o, svc) => o.services?.[svc]?.deploy?.resources?.reservations?.devices ?? [];
allowedRow("G9K", "G11 passes an override that reserves a GPU for ollama (driver nvidia, capabilities [gpu], count 1)",
  ["  ollama:", ...gpu("nvidia")],
  (o) => [devicesOf(o, "ollama").length !== 1 && "ollama's GPU reservation"],
  ["G11_OK"]);
refusedRow("G9K", "G11 refuses an override that reserves a GPU for the console, by G9K, naming the console's deploy.resources.reservations.devices",
  ["  console:", ...gpu("nvidia")],
  (o) => [devicesOf(o, "console").length !== 1 && "the console's GPU reservation"],
  [kKey("console", "deploy.resources.reservations.devices")]);
refusedRow("G9K", "G11 refuses an override that reserves ollama a device with driver: other, by G9K, naming the entry",
  ["  ollama:", ...gpu("other")],
  (o) => [devicesOf(o, "ollama")[0]?.driver !== "other" && "ollama's driver other"],
  [`${K_LINE}ollama's deploy.resources.reservations.devices entry 1 isn't`]);
refusedRow("G9K", "G11 refuses an override whose ollama GPU entry has another key (options), by G9K, naming the entry",
  ["  ollama:", ...gpu("nvidia", ["              options:", '                virtualization: "false"'])],
  (o) => [!devicesOf(o, "ollama")[0]?.options && "ollama's entry options"],
  [`${K_LINE}ollama's deploy.resources.reservations.devices entry 1 isn't`]);
// Round 1's allowlist fixtures, each refused by G9K now.
refusedRow("G9K", "G11 refuses an override that binds /proc/1/root (the host's root) into the console, by G9K, naming the console's volumes",
  ["  console:", "    volumes:", "      - /proc/1/root:/host-root:ro"],
  (o) => [!mounts(o.services?.console).some((m) => m.type === "bind" && m.source === "/proc/1/root") && "console's /proc/1/root bind"],
  [kKey("console", "volumes")]);
refusedRow("G9K", "G11 refuses an override's top-level secret with file: /var/run/docker.sock that the console gets, by G9K, naming the console's secrets and the secret",
  ["  console:", "    secrets: [d]", "secrets:", "  d:", "    file: /var/run/docker.sock"],
  (o) => [o.secrets?.d?.file !== "/var/run/docker.sock" && "secret d's file", !(o.services?.console?.secrets ?? []).some((e) => (e?.source ?? e) === "d") && "console's secret d"],
  [kKey("console", "secrets"), kAdded("secret", "d")]);
refusedRow("G9K", "G11 refuses an override's top-level config with file: /var/run/docker.sock that the console gets, by G9K, naming the console's configs and the config",
  ["  console:", "    configs: [d]", "configs:", "  d:", "    file: /var/run/docker.sock"],
  (o) => [o.configs?.d?.file !== "/var/run/docker.sock" && "config d's file", !(o.services?.console?.configs ?? []).some((e) => (e?.source ?? e) === "d") && "console's config d"],
  [kKey("console", "configs"), kAdded("config", "d")]);
refusedRow("G9K", "G11 refuses an override's top-level volume bound to /etc (driver_opts o: bind) that the console mounts, by G9K, naming the console's volumes and the volume",
  ["  console:", "    volumes:", "      - hostetc:/host-etc", "volumes:", "  hostetc:", "    driver: local", "    driver_opts:", "      type: none", "      o: bind", "      device: /etc"],
  (o) => [o.volumes?.hostetc?.driver_opts?.device !== "/etc" && "the hostetc volume's device", !mountsOn(o, "console", "hostetc") && "console's hostetc mount"],
  [kKey("console", "volumes"), kAdded("volume", "hostetc")]);
refusedRow("G9K", "G11 refuses an override's build context /etc (the console), additional context / (the gateway) and Dockerfile outside its context (egress), by G9K, naming each build",
  ["    build:", "      additional_contexts:", "        hostroot: /", "  console:", "    build:", "      context: /etc", "  egress:", "    build:", "      dockerfile: /etc/Dockerfile.host"],
  (o) => [o.services?.console?.build?.context !== "/etc" && "console's build context", o.services?.gateway?.build?.additional_contexts?.hostroot !== "/" && "the gateway's additional context",
    o.services?.egress?.build?.dockerfile !== "/etc/Dockerfile.host" && "egress's Dockerfile"],
  [kKey("console", "build"), kKey("gateway", "build"), kKey("egress", "build")]);
refusedRow("G9", "G11 refuses an override that gives the console device_cgroup_rules, by G9, and exits 1",
  ["  console:", '    device_cgroup_rules: ["c 1:3 mr"]'],
  (o) => [!(o.services?.console?.device_cgroup_rules ?? []).length && "console's device_cgroup_rules"],
  [`${G9_LINE}console has device_cgroup_rules`]);
refusedRow("G9", "G11 refuses an override that gives the console security_opt seccomp=unconfined, by G9, and exits 1",
  ["  console:", '    security_opt: ["seccomp=unconfined"]'],
  (o) => [!(o.services?.console?.security_opt ?? []).some((x) => String(x).includes("unconfined")) && "console's security_opt"],
  [`${G9_LINE}console has security_opt`]);
refusedRow("G9", "G11 refuses an override that gives the console security_opt systempaths=unconfined, by G9, and exits 1",
  ["  console:", '    security_opt: ["systempaths=unconfined"]'],
  (o) => [!(o.services?.console?.security_opt ?? []).some((x) => String(x).includes("systempaths")) && "console's security_opt"],
  [`${G9_LINE}console has security_opt`]);

// G9E (round 2's S2-4): an engine path the stack's own files get from .env, with no override at all (FULL is BASE), is
// refused by the engine containment. The stack's folder here is its own, with a .env that sets MINDSTONE_MONGO_DATA,
// which compose.yml interpolates into mongodb's bind.
for (const path of ["/var/lib/docker", "/var/lib/containerd"]) {
  const text = `G11 refuses a stack whose .env sets MINDSTONE_MONGO_DATA=${path} (no override), by the engine containment, naming mongodb's bind`;
  try {
    const dir = mkdtempSync(join(WORK, "envdata."));
    for (const f of ["gateway.env", "console.env", "search.env", "librechat.yaml"]) writeFileSync(join(dir, f), "");
    writeFileSync(join(dir, ".env"), `MINDSTONE_MONGO_DATA=${path}\n`);
    const full = installerConfig([BASE, OVERLAY, ...PROJECT_OVERLAYS], PROJECT_ENV, dir);
    const o = JSON.parse(full);
    const r = rules(pair(full, full));
    row("G9E", text, [!mounts(o.services?.mongodb).some((m) => m.type === "bind" && m.source === path) && `the fixture's mongodb bind of ${path} isn't in the config`,
      ...refusedOnly(r), !hasLine(r, `${G9_LINE}mongodb binds ${path}`) && `no line ${show(`${G9_LINE}mongodb binds ${path}`)} (${r.shown})`]);
  } catch (error) {
    row("G9E", text, [`the fixture didn't resolve: ${error.message}`]);
  }
}
const NOT_JSON = "G11_UNREADABLE the input on stdin isn't JSON";
const NOT_PAIR = "G11_UNREADABLE the JSON on stdin isn't {full, base}, each a resolved compose config (a name and services)";
for (const [what, input, line] of [
  ["stdin that isn't JSON", "services: {}\n", NOT_JSON],
  ["empty stdin", "", NOT_JSON],
  ["JSON that isn't {full, base} (one compose config, as before the base was read)", '{"name":"x","services":{}}', NOT_PAIR],
  ["JSON that isn't a compose config (no name)", '{"full":{"services":{}},"base":{"services":{}}}', NOT_PAIR],
  ["a JSON list", "[]", NOT_PAIR],
]) {
  const r = rules(input);
  row("G11", `the rules module's CLI answers G11_UNREADABLE and exits 2 on ${what}`, r.status === 2 && same(r.lines, [line]) ? [] : [r.shown]);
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

if (failed > 0) console.log(`${failed} row(s) failed.`);
else console.log("PASS: the per-agent stack overlay keeps the guard's socket to the guard and the manager, the Docker socket to the guard, and the images and the entrypoint make what it mounts (#396 S5a)");
await drainThenExit(failed ? 1 : 0);
