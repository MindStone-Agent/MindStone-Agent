// The engine guard (#396): the only process in the stack that reaches the container engine. It has no network; the
// sandbox manager asks it for a fixed set of calls over a Unix socket (guard-rpc.schema.json), and it sends the engine
// only the requests in engine-requests.schema.json, each built from its own template and compared in full before a
// byte is written. Design: docs/refactor/MULTI_USER_AGENTS_DESIGN.md section 8.3.
//
// Rules (each with a row in scripts/smoke-sandbox-guard.mjs, and a mutant in scripts/smoke-sandbox-guard-mutation.sh):
//   R3  only the calls in the schema; anything else is refused before any engine request
//   R4  every container body equals the template for this id and spec, and keeps every invariant whatever the
//       template says; the spec's values are checked here, never trusted from the manager
//   R4b every network body equals the template, internal, IPv6 off
//   R4c one sink (engineCall): nothing reaches the engine that isn't in the frozen schema
//   R5  connects attach exactly this install's gateway and egress, found by label before every call, never kept
//   R6  the engine must enforce limits and filter syscalls, or every call answers engine_unsupported
//   R7  every act is on an object labeled for this install and this id, read by inspect just before it
// The guard never pulls, builds or execs. One JSON line per call on stdout: call, id, outcome, never a secret.

import { request as httpRequest, createServer } from "node:http";
import { chmodSync, lchownSync, lstatSync, statSync, unlinkSync } from "node:fs";
import { fileURLToPath } from "node:url";
import {
  GUARD_CALL_MAX_BYTES, configuredAgentSandboxId, validateEngineRequest, validateGuardAnswer, validateGuardCall,
} from "./contract.mjs";

export const API = "/v1.47";
const GIT_SPELLINGS = [".git", ".giT", ".gIt", ".gIT", ".Git", ".GiT", ".GIt", ".GIT"];
// MINDSTONE_SANDBOX_ID (contract version 2) names the sandbox to the egress proxy. It is not a credential: the proxy
// must decide by the network a connection arrives on and the credential, which is pinned here separately.
const BASE_ENV = ["SANDBOX_TOKEN_SHA256", "SANDBOX_DEFAULT_TIMEOUT_SECONDS", "SANDBOX_MAX_TIMEOUT_SECONDS", "MINDSTONE_SANDBOX_EGRESS_PROXY", "MINDSTONE_SANDBOX_EGRESS_CREDENTIAL", "MINDSTONE_SANDBOX_ID"];
// SANDBOX_PROJECT_HOST_DIR is #618's (compose.project.yml passes it; the exec server reads it), though the approved
// plan's list left it out.
const PROJECT_ENV = ["SANDBOX_PROJECT_DIR", "SANDBOX_SCRATCH_DIR", "SANDBOX_PROJECT_HOST_DIR", "SANDBOX_PROJECT_EXPECT"];
const EGRESS_PROXY = "http://egress:3128";
// Contract version 3: the project folder a container was made with, as the host approved it (MINDSTONE_PROJECT_ID), or
// "none". It comes from the guard's own environment, never from the caller, so the manager can tell a container made
// for another approval, or with none, from a current one.
const PROJECT_LABEL = "com.mindstone.sandbox.project";
// Contract version 3: start starts only a container this guard process created and hasn't started, within this
// long of its create. Nothing restarts a stopped sandbox: the manager creates it again (R16).
const START_WITHIN_MS = 60_000;
const TMP_MB = 512;
const SHM_MB = 64;
const EXEC_SERVER_MB = 256;
const TIMEOUT_CEILING = 1800;
const CONFIGURED_DEFAULT_TIMEOUT = 300;
// Keys a container body must never carry, whatever the template says (R4 b).
const FORBIDDEN_TOP = ["Entrypoint", "Cmd", "Volumes", "GroupAdd"];
const FORBIDDEN_HOST = [
  "Binds", "VolumeDriver", "VolumesFrom", "MaskedPaths", "ReadonlyPaths", "GroupAdd", "CapAdd", "Devices", "DeviceRequests",
  "DeviceCgroupRules", "CgroupParent", "Sysctls", "Annotations", "Ulimits", "StorageOpt", "LogConfig", "Dns", "DnsOptions",
  "DnsSearch", "ExtraHosts", "Links", "PortBindings", "PublishAllPorts", "AutoRemove", "ContainerIDFile", "Isolation",
  "Cgroup", "PidMode", "UTSMode", "UsernsMode", "OomScoreAdj", "ShmSize",
];

const OCTET = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
export const IPV4 = new RegExp(`^${OCTET}(\\.${OCTET}){3}$`);
export const IPV4_CIDR = new RegExp(`^${OCTET}(\\.${OCTET}){3}/(3[0-2]|[12]?[0-9])$`);
const ipv4Number = (address) => address.split(".").reduce((n, octet) => n * 256 + Number(octet), 0);
/** Whether an IPv4 address is inside an IPv4 CIDR subnet. */
export function inSubnet(address, cidr) {
  const [base, bits] = cidr.split("/");
  const size = 2 ** (32 - Number(bits));
  return Math.floor(ipv4Number(address) / size) === Math.floor(ipv4Number(base) / size);
}

export class GuardError extends Error {
  constructor(code, detail) {
    super(detail ?? code);
    this.code = code;
  }
}

// --- Configuration: the guard's own environment, written by the installer. The manager can't set any of it. ---

/** A size as compose writes it ("2g", "512m", "1024k", or bytes), in MB. NaN when it isn't one. */
export function sizeMb(value) {
  const m = /^\s*([0-9]+)\s*([kmg]?)b?\s*$/i.exec(String(value ?? ""));
  if (!m) return Number.NaN;
  const n = Number(m[1]);
  const unit = m[2].toLowerCase();
  if (unit === "g") return n * 1024;
  if (unit === "m") return n;
  if (unit === "k") return Math.floor(n / 1024);
  return Math.floor(n / 1048576);
}

export function loadGuardConfig(env = process.env) {
  const problems = [];
  const need = (name, pattern) => {
    const value = env[name];
    if (value === undefined || value === "" || (pattern && !pattern.test(value))) problems.push(name);
    return value ?? "";
  };
  const config = {
    installId: need("MINDSTONE_INSTALL_ID", /^[0-9a-f]{32}$/),
    project: need("MINDSTONE_COMPOSE_PROJECT", /^[a-z0-9][a-z0-9_-]{0,62}$/),
    image: need("MINDSTONE_SANDBOX_IMAGE", /^[A-Za-z0-9][A-Za-z0-9._/:@-]{0,254}$/),
    engineSocket: env.MINDSTONE_DOCKER_SOCKET_PATH || "/var/run/docker.sock",
    listenSocket: env.MINDSTONE_GUARD_SOCKET || "/run/mindstone-guard/guard.sock",
    // The group the guard and the manager share, and nothing else: the guard's socket is 0660 in it.
    socketGid: env.MINDSTONE_GUARD_SOCKET_GID ?? "",
    ceilings: {
      memoryMb: sizeMb(env.MINDSTONE_SANDBOX_MEMORY ?? "2g"),
      cpus: Math.floor(Number(env.MINDSTONE_SANDBOX_CPUS ?? "2")),
      pids: Number(env.MINDSTONE_SANDBOX_PIDS ?? "512"),
      workspaceMb: sizeMb(env.MINDSTONE_SANDBOX_WORKSPACE_SIZE ?? "1g"),
      commandTimeoutSeconds: TIMEOUT_CEILING,
    },
    scratchMb: sizeMb(env.MINDSTONE_SANDBOX_SCRATCH_SIZE ?? "1g"),
    // R12: the guard's own count of sandbox networks never passes the host's ceiling, whatever the manager asks.
    maxRunning: Number(env.MINDSTONE_SANDBOX_MAX_RUNNING ?? "16"),
    runtime: env.MINDSTONE_SANDBOX_RUNTIME || "",
    bridgeInhibitIpv4: env.MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4 === "1",
    projectDir: env.MINDSTONE_PROJECT_DIR || "",
    projectId: env.MINDSTONE_PROJECT_ID || "",
    projectCaseless: env.MINDSTONE_PROJECT_CASELESS === "1",
    projectUid: env.MINDSTONE_SANDBOX_UID || "1000",
    projectGid: env.MINDSTONE_SANDBOX_GID || "1000",
    projectAgentSandboxId: "",
  };
  for (const [name, value] of Object.entries(config.ceilings)) if (!Number.isInteger(value) || value < 1) problems.push(`ceiling ${name}`);
  if (!Number.isInteger(config.scratchMb) || config.scratchMb < 1) problems.push("MINDSTONE_SANDBOX_SCRATCH_SIZE");
  if (!Number.isInteger(config.maxRunning) || config.maxRunning < 1) problems.push("MINDSTONE_SANDBOX_MAX_RUNNING");
  if (!/^[1-9][0-9]{0,9}$/.test(config.socketGid)) problems.push("MINDSTONE_GUARD_SOCKET_GID");
  if (config.runtime !== "" && config.runtime !== "runsc") problems.push("MINDSTONE_SANDBOX_RUNTIME");
  if (config.projectDir !== "") {
    if (!/^\/[^\u0000\n\r]{0,4094}$/.test(config.projectDir) || config.projectDir.endsWith("/")) problems.push("MINDSTONE_PROJECT_DIR");
    if (!/^(native-linux|vm):[0-9]{1,20}:[0-9]{1,20}$/.test(config.projectId)) problems.push("MINDSTONE_PROJECT_ID");
    if (!/^[1-9][0-9]{0,9}$/.test(config.projectUid) || !/^[1-9][0-9]{0,9}$/.test(config.projectGid)) problems.push("MINDSTONE_SANDBOX_UID/GID");
    if (config.runtime !== "") problems.push("MINDSTONE_SANDBOX_RUNTIME with a project folder (not measured)");
    config.projectAgentSandboxId = configuredAgentSandboxId(env.MINDSTONE_PROJECT_AGENT || "default");
  }
  return { config, problems };
}

// --- The templates. ---

export const sandboxName = (config, id) => `${config.project}-sbx-${id}`;
const isUserAgent = (id) => id.startsWith("ua-");
// The limits label's value; the sandbox manager compares it to decide whether a running container is current.
export const canonicalLimits = (limits) => JSON.stringify({
  memoryMb: limits.memoryMb, cpus: limits.cpus, pids: limits.pids, workspaceMb: limits.workspaceMb, commandTimeoutSeconds: limits.commandTimeoutSeconds,
});

export function networkLabels(config, id) {
  return { "com.mindstone.sandbox": "1", "com.mindstone.install": config.installId, "com.mindstone.sandbox.id": id };
}

export function buildNetworkBody(config, id) {
  return {
    Name: sandboxName(config, id),
    Driver: "bridge",
    Internal: true,
    EnableIPv6: false,
    Labels: networkLabels(config, id),
    ...(config.bridgeInhibitIpv4 ? { Options: { "com.docker.network.bridge.inhibit_ipv4": "true" } } : {}),
  };
}

function projectMounts(config) {
  const spellings = config.projectCaseless ? GIT_SPELLINGS : [".git"];
  return [
    { Type: "bind", Source: config.projectDir, Target: "/workspace/project", ReadOnly: false, BindOptions: { CreateMountpoint: false } },
    ...spellings.map((spelling) => ({ Type: "bind", Source: `${config.projectDir}/.git`, Target: `/workspace/project/${spelling}`, ReadOnly: true, BindOptions: { CreateMountpoint: false } })),
  ];
}

export function buildContainerBody(config, id, spec, imageId) {
  const { limits } = spec;
  const user = isUserAgent(id);
  const project = spec.project === true;
  const uid = project ? config.projectUid : "1000";
  const gid = project ? config.projectGid : "1000";
  const name = sandboxName(config, id);
  const env = [
    `SANDBOX_TOKEN_SHA256=${spec.tokenSha256}`,
    `SANDBOX_DEFAULT_TIMEOUT_SECONDS=${user ? limits.commandTimeoutSeconds : Math.min(CONFIGURED_DEFAULT_TIMEOUT, limits.commandTimeoutSeconds)}`,
    `SANDBOX_MAX_TIMEOUT_SECONDS=${limits.commandTimeoutSeconds}`,
    `MINDSTONE_SANDBOX_EGRESS_PROXY=${EGRESS_PROXY}`,
    `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${spec.egressCredential}`,
    `MINDSTONE_SANDBOX_ID=${id}`,
    ...(project ? [
      "SANDBOX_PROJECT_DIR=/workspace/project",
      "SANDBOX_SCRATCH_DIR=/scratch",
      `SANDBOX_PROJECT_HOST_DIR=${config.projectDir}`,
      `SANDBOX_PROJECT_EXPECT=${config.projectId}`,
    ] : []),
  ];
  const tmpfs = {
    "/workspace": `rw,exec,nosuid,nodev,size=${limits.workspaceMb}m,uid=${uid},gid=${gid},mode=0755`,
    "/tmp": `rw,noexec,nosuid,nodev,size=${TMP_MB}m,mode=1777`,
    ...(project ? { "/scratch": `rw,exec,nosuid,nodev,size=${config.scratchMb}m,uid=${uid},gid=${gid},mode=0700` } : {}),
  };
  const mounts = user ? [] : [
    { Type: "volume", Source: `${config.project}_skill-files`, Target: "/skills", ReadOnly: true },
    ...(project ? projectMounts(config) : []),
  ];
  return {
    Image: imageId,
    User: `${uid}:${gid}`,
    Hostname: "sandbox",
    Env: env,
    Labels: {
      ...networkLabels(config, id),
      "com.mindstone.sandbox.token": spec.tokenSha256,
      "com.mindstone.sandbox.image": imageId,
      "com.mindstone.sandbox.limits": canonicalLimits(limits),
      [PROJECT_LABEL]: project ? config.projectId : "none",
    },
    HostConfig: {
      Init: true,
      ReadonlyRootfs: true,
      Privileged: false,
      CapDrop: ["ALL"],
      SecurityOpt: ["no-new-privileges:true"],
      IpcMode: "private",
      CgroupnsMode: "private",
      RestartPolicy: { Name: "no" },
      NetworkMode: name,
      Memory: limits.memoryMb * 1048576,
      MemorySwap: limits.memoryMb * 1048576,
      NanoCpus: limits.cpus * 1000000000,
      PidsLimit: limits.pids,
      ...(config.runtime ? { Runtime: config.runtime } : {}),
      Tmpfs: tmpfs,
      ...(mounts.length > 0 ? { Mounts: mounts } : {}),
    },
    NetworkingConfig: { EndpointsConfig: { [name]: { Aliases: [`sbx-${id}`] } } },
  };
}

// --- R4: the spec, the body, the network body. ---

export function deepEqual(a, b) {
  if (a === b) return true;
  if (typeof a !== typeof b || a === null || b === null || typeof a !== "object") return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) return a.length === b.length && a.every((v, i) => deepEqual(v, b[i]));
  const ka = Object.keys(a);
  const kb = Object.keys(b);
  return ka.length === kb.length && ka.every((k) => Object.hasOwn(b, k) && deepEqual(a[k], b[k]));
}

/** The spec's values, checked here whatever the manager checked (R4, R29). */
export function assertSpec(config, id, spec) {
  const { limits } = spec;
  for (const [name, ceiling] of Object.entries(config.ceilings)) {
    if (!Number.isInteger(limits[name]) || limits[name] < 1) throw new GuardError("invalid_call", `${name} isn't a positive integer`);
    if (limits[name] > ceiling) throw new GuardError("over_ceiling", `${name} ${limits[name]} is over the host's ceiling ${ceiling}`);
  }
  if (!/^[0-9a-f]{64}$/.test(spec.tokenSha256)) throw new GuardError("invalid_call", "the token hash isn't 64 lower-case hex");
  if (!/^[A-Za-z0-9_-]{43}$/.test(spec.egressCredential)) throw new GuardError("invalid_call", "the egress credential isn't 43 base64url characters");
  if (spec.project === true && (config.projectDir === "" || id !== config.projectAgentSandboxId)) {
    throw new GuardError("project_not_allowed", "the project folder is mounted only for the agent the host approved");
  }
  const tmpfsMb = limits.workspaceMb + TMP_MB + SHM_MB + (spec.project === true ? config.scratchMb : 0);
  if (tmpfsMb + EXEC_SERVER_MB > limits.memoryMb) {
    throw new GuardError("limits_inconsistent", `the in-memory folders (${tmpfsMb} MB) and the exec server (${EXEC_SERVER_MB} MB) don't fit in ${limits.memoryMb} MB`);
  }
}

const refuse = (rule, detail) => { throw new GuardError("invalid_call", `${rule}: ${detail}`); };

/** R4 (b): checked on every body whatever the template says. ctx: { config, id, spec, imageId }. */
export function assertSandboxInvariants(body, ctx) {
  const { config, id, spec, imageId } = ctx;
  const host = body.HostConfig ?? {};
  const name = sandboxName(config, id);
  const project = spec.project === true;
  if (body.Image !== imageId) refuse("R4 Image", "not the image pinned at the guard's start");
  for (const key of FORBIDDEN_TOP) if (Object.hasOwn(body, key)) refuse(`R4 ${key}`, "present");
  for (const key of FORBIDDEN_HOST) if (Object.hasOwn(host, key)) refuse(`R4 HostConfig.${key}`, "present");
  const names = (body.Env ?? []).map((entry) => String(entry).split("=")[0]);
  const allowed = [...BASE_ENV, ...(project ? PROJECT_ENV : [])];
  if (names.length !== allowed.length || !allowed.every((n) => names.filter((m) => m === n).length === 1)) refuse("R4 Env", `names ${names.join(",")}`);
  const envValue = (n) => body.Env.find((entry) => entry.startsWith(`${n}=`)).slice(n.length + 1);
  if (envValue("SANDBOX_TOKEN_SHA256") !== spec.tokenSha256) refuse("R4 Env", "the token hash isn't the spec's");
  if (envValue("MINDSTONE_SANDBOX_EGRESS_PROXY") !== EGRESS_PROXY) refuse("R4 Env", "another egress proxy");
  if (envValue("MINDSTONE_SANDBOX_EGRESS_CREDENTIAL") !== spec.egressCredential) refuse("R4 Env", "the credential isn't the spec's");
  if (envValue("MINDSTONE_SANDBOX_ID") !== id) refuse("R4 Env", "MINDSTONE_SANDBOX_ID isn't the id being created");
  const maxTimeout = Number(envValue("SANDBOX_MAX_TIMEOUT_SECONDS"));
  const defaultTimeout = Number(envValue("SANDBOX_DEFAULT_TIMEOUT_SECONDS"));
  if (maxTimeout !== spec.limits.commandTimeoutSeconds || maxTimeout > TIMEOUT_CEILING) refuse("R4 Env", "the maximum timeout");
  if (defaultTimeout !== (isUserAgent(id) ? maxTimeout : Math.min(CONFIGURED_DEFAULT_TIMEOUT, maxTimeout))) refuse("R4 Env", "the default timeout");
  if (project) {
    if (envValue("SANDBOX_PROJECT_HOST_DIR") !== config.projectDir) refuse("R4 Env", "SANDBOX_PROJECT_HOST_DIR isn't the approved folder");
    if (envValue("SANDBOX_PROJECT_EXPECT") !== config.projectId) refuse("R4 Env", "SANDBOX_PROJECT_EXPECT isn't the approved folder's identity");
  }
  const wantUser = project ? `${config.projectUid}:${config.projectGid}` : "1000:1000";
  if (body.User !== wantUser || !/^[1-9][0-9]*:[1-9][0-9]*$/.test(String(body.User))) refuse("R4 User", String(body.User));
  if (host.Privileged !== false) refuse("R4 Privileged", "not false");
  if (!deepEqual(host.CapDrop, ["ALL"])) refuse("R4 CapDrop", "not [ALL]");
  if (host.ReadonlyRootfs !== true) refuse("R4 ReadonlyRootfs", "not true");
  if (!deepEqual(host.SecurityOpt, ["no-new-privileges:true"])) refuse("R4 SecurityOpt", JSON.stringify(host.SecurityOpt));
  if (host.IpcMode !== "private") refuse("R4 IpcMode", "not private");
  if (host.CgroupnsMode !== "private") refuse("R4 CgroupnsMode", "not private");
  if (host.Init !== true) refuse("R4 Init", "not true");
  if (!deepEqual(host.RestartPolicy, { Name: "no" })) refuse("R4 RestartPolicy", "not no");
  if (host.OomKillDisable !== undefined && host.OomKillDisable !== false) refuse("R4 OomKillDisable", "set");
  if (host.NetworkMode !== name) refuse("R4 NetworkMode", "not the sandbox's own network");
  if (!deepEqual(body.NetworkingConfig, { EndpointsConfig: { [name]: { Aliases: [`sbx-${id}`] } } })) refuse("R4 NetworkingConfig", "not only the sandbox's own network and alias");
  if (Object.hasOwn(host, "Runtime") ? host.Runtime !== config.runtime || config.runtime === "" : config.runtime !== "") refuse("R4 Runtime", "not the host's choice");
  if (host.Memory !== host.MemorySwap) refuse("R4 Memory", "swap isn't equal to memory");
  if (host.Memory !== spec.limits.memoryMb * 1048576 || spec.limits.memoryMb > config.ceilings.memoryMb) refuse("R4 Memory", "not the spec's, or over the ceiling");
  if (host.NanoCpus !== spec.limits.cpus * 1000000000 || spec.limits.cpus > config.ceilings.cpus) refuse("R4 NanoCpus", "not the spec's, or over the ceiling");
  if (host.PidsLimit !== spec.limits.pids || spec.limits.pids > config.ceilings.pids) refuse("R4 PidsLimit", "not the spec's, or over the ceiling");
  const wantMounts = isUserAgent(id) ? undefined : [
    { Type: "volume", Source: `${config.project}_skill-files`, Target: "/skills", ReadOnly: true },
    ...(project ? projectMounts(config) : []),
  ];
  if (!deepEqual(host.Mounts, wantMounts)) refuse("R4 Mounts", "not exactly the agent's mounts");
  const uid = project ? config.projectUid : "1000";
  const gid = project ? config.projectGid : "1000";
  const wantTmpfs = {
    "/workspace": `rw,exec,nosuid,nodev,size=${spec.limits.workspaceMb}m,uid=${uid},gid=${gid},mode=0755`,
    "/tmp": `rw,noexec,nosuid,nodev,size=${TMP_MB}m,mode=1777`,
    ...(project ? { "/scratch": `rw,exec,nosuid,nodev,size=${config.scratchMb}m,uid=${uid},gid=${gid},mode=0700` } : {}),
  };
  if (!deepEqual(host.Tmpfs, wantTmpfs)) refuse("R4 Tmpfs", "not exactly the agent's in-memory folders");
  const wantLabels = {
    ...networkLabels(config, id),
    "com.mindstone.sandbox.token": spec.tokenSha256,
    "com.mindstone.sandbox.image": imageId,
    "com.mindstone.sandbox.limits": canonicalLimits(spec.limits),
    [PROJECT_LABEL]: project ? config.projectId : "none",
  };
  if (!deepEqual(body.Labels, wantLabels)) refuse("R4 Labels", "not exactly the sandbox's labels");
}

/** R4: (a) the body equals the template's, key for key, and (b) every invariant holds. */
export function assertSandboxBody(body, template, ctx) {
  if (!deepEqual(body, template)) refuse("R4 (a)", "the body isn't the template's");
  assertSandboxInvariants(body, ctx);
}

/** R4b, checked on every network body whatever the template says. */
export function assertNetworkBody(body, template, config, id) {
  if (!deepEqual(body, template)) refuse("R4b (a)", "the body isn't the template's");
  if (body.Name !== sandboxName(config, id)) refuse("R4b Name", "not the sandbox's");
  if (body.Driver !== "bridge") refuse("R4b Driver", "not bridge");
  if (body.Internal !== true) refuse("R4b Internal", "not true");
  if (body.EnableIPv6 !== false) refuse("R4b EnableIPv6", "not false");
  for (const key of ["EnableIPv4", "IPAM", "ConfigFrom"]) if (Object.hasOwn(body, key)) refuse(`R4b ${key}`, "present");
  for (const key of ["Attachable", "Ingress", "ConfigOnly"]) if (Object.hasOwn(body, key) && body[key] !== false) refuse(`R4b ${key}`, "set");
  if (Object.hasOwn(body, "Scope") && body.Scope !== "local") refuse("R4b Scope", "not local");
  const wantOptions = config.bridgeInhibitIpv4 ? { "com.docker.network.bridge.inhibit_ipv4": "true" } : undefined;
  if (!deepEqual(body.Options, wantOptions)) refuse("R4b Options", "not exactly the bridge option the host chose");
  if (!deepEqual(body.Labels, networkLabels(config, id))) refuse("R4b Labels", "not exactly the sandbox's labels");
}

// --- R4c: the one sink. ---

/**
 * The only function that writes to the engine's socket. request: { method, path, query?, body? }. It refuses, before
 * a byte is written, anything the frozen schema doesn't allow, then the runtime rules: this install's id in every
 * filter, the pinned image, engine ids the guard itself created or listed, and a body equal to `expectBody`.
 * known: { sandbox, stack, volume }. A sandbox's container or network is acted on only by a sandbox id; this install's
 * gateway and egress (stack, found for this call) are only inspected and only ever the Container of a connect or
 * disconnect; a volume only by a name the guard listed.
 */
export function createEngineCall({ config, socketPath, known, onWrite }) {
  return async function engineCall(request, expectBody) {
    const bytes = request.body === undefined ? undefined : Buffer.from(JSON.stringify(request.body), "utf8");
    const checked = { method: request.method, path: request.path, ...(request.query ? { query: request.query } : {}), ...(bytes ? { body: JSON.parse(bytes.toString("utf8")) } : {}) };
    const valid = validateEngineRequest(checked);
    if (!valid.valid) throw new GuardError("invalid_call", `R4c: the engine request isn't in the schema (${valid.errors.slice(0, 2).map((e) => `${e.at} ${e.rule}`).join("; ")})`);
    const filters = checked.query?.filters;
    if (filters !== undefined && !filters.includes(`=${config.installId}"`)) throw new GuardError("invalid_call", "R4c: a filter for another install");
    const image = /^\/v1\.47\/images\/(.+)\/json$/.exec(checked.path);
    if (image && image[1] !== config.image) throw new GuardError("invalid_call", "R4c: not the sandbox image");
    const engineId = /^\/v1\.47\/(containers|networks)\/([0-9a-f]{64})(\/json)?/.exec(checked.path);
    const inspectsContainer = engineId && engineId[1] === "containers" && engineId[3] === "/json" && checked.method === "GET";
    if (engineId && !(known.sandbox.has(engineId[2]) || (inspectsContainer && known.stack.has(engineId[2])))) {
      throw new GuardError("invalid_call", "R4c: an engine id the guard didn't create or list as a sandbox's");
    }
    const volume = /^\/v1\.47\/volumes\/([^/]+)$/.exec(checked.path);
    if (volume && !known.volume.has(volume[1])) throw new GuardError("invalid_call", "R4c: a volume the guard didn't list");
    if (checked.body?.Container !== undefined && !known.stack.has(checked.body.Container)) throw new GuardError("invalid_call", "R4c: a connect or disconnect of anything but this install's gateway or egress");
    if (checked.body !== undefined && checked.body.Container === undefined && !deepEqual(checked.body, expectBody)) {
      throw new GuardError("invalid_call", "R4c: the body isn't the one its check passed");
    }
    const search = checked.query ? `?${new URLSearchParams(checked.query).toString()}` : "";
    onWrite?.(checked);
    return new Promise((resolve, reject) => {
      const req = httpRequest({
        socketPath, method: checked.method, path: `${checked.path}${search}`,
        headers: { host: "docker", ...(bytes ? { "content-type": "application/json", "content-length": bytes.length } : {}) },
      }, (res) => {
        const chunks = [];
        res.on("data", (chunk) => chunks.push(chunk));
        res.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          let json;
          try { json = text === "" ? undefined : JSON.parse(text); } catch { json = undefined; }
          resolve({ status: res.statusCode ?? 0, json });
        });
      });
      req.on("error", (error) => reject(new GuardError("engine_error", `the engine can't be reached (${error.code ?? "error"})`)));
      req.setTimeout(30000, () => req.destroy(new Error("timeout")));
      if (bytes) req.write(bytes);
      req.end();
    });
  };
}

// --- The guard. ---

const MIN_VERSIONS = [[26, 0, 0], [25, 0, 5], [23, 0, 11]];
function versionOk(version) {
  const m = /^(\d+)\.(\d+)\.(\d+)/.exec(String(version ?? ""));
  if (!m) return false;
  const v = [Number(m[1]), Number(m[2]), Number(m[3])];
  if (v[0] > 26 || (v[0] === 26)) return true;
  const floor = MIN_VERSIONS.find((f) => f[0] === v[0]);
  if (!floor) return false;
  return v[1] > floor[1] || (v[1] === floor[1] && v[2] >= floor[2]);
}

/** R6: why the engine can't be used, or "" when it can. */
export function engineProblem(version, info) {
  if (!versionOk(version?.Version)) return `the engine ${version?.Version ?? "(unknown)"} is older than 26.0, 25.0.5 or 23.0.11 (CVE-2024-29018)`;
  if (info?.MemoryLimit !== true || info?.PidsLimit !== true || info?.CpuCfsQuota !== true) return "the engine doesn't enforce memory, process or CPU limits";
  if (info?.SwapLimit !== true) return "the engine doesn't account swap, so memory and swap can't be held equal";
  const seccomp = (info?.SecurityOptions ?? []).map((o) => String(o)).find((o) => o.split(",").includes("name=seccomp"));
  if (!seccomp) return "the engine runs containers without seccomp";
  const profile = seccomp.split(",").find((part) => part.startsWith("profile="))?.slice("profile=".length);
  if (profile !== "builtin" && profile !== "default") return `the engine's seccomp profile is ${profile ?? "(none)"}, not its built-in one`;
  return "";
}

export function createGuard({ config, engineSocket = config.engineSocket, log = (line) => process.stdout.write(`${line}\n`), onWrite, now = Date.now } = {}) {
  const known = { sandbox: new Set(), stack: new Set(), volume: new Set() };
  const listed = { container: new Set(), network: new Set(), volume: new Set() };
  const engineCall = createEngineCall({ config, socketPath: engineSocket, known, onWrite });
  const state = { serving: false, reason: "the guard hasn't checked the engine yet", imageId: "", projectEngineOk: false };
  let queue = Promise.resolve();
  // Containers this guard created and hasn't started yet: engine id -> when it was created.
  const unstarted = new Map();

  const engineFail = (response, what) => new GuardError("engine_error", `${what} answered ${response.status}`);
  const labelsOk = (labels, id) => labels?.["com.mindstone.install"] === config.installId && (id === undefined || labels?.["com.mindstone.sandbox.id"] === id);
  // A sandbox container or network carries com.mindstone.sandbox=1 too: another object of this install isn't one.
  const sandboxLabelsOk = (labels, id) => labelsOk(labels, id) && labels?.["com.mindstone.sandbox"] === "1";

  async function start() {
    const version = await engineCall({ method: "GET", path: `${API}/version` });
    if (version.status === 400) { state.reason = "the engine can't serve Docker API 1.47"; return; }
    if (version.status !== 200) { state.reason = `the engine's version answered ${version.status}`; return; }
    const info = await engineCall({ method: "GET", path: `${API}/info` });
    if (info.status !== 200) { state.reason = `the engine's info answered ${info.status}`; return; }
    const problem = engineProblem(version.json, info.json);
    if (problem) { state.reason = problem; return; }
    // The project folder is mounted only on an engine #618 accepts one on: Linux containers, not rootless, no user
    // namespace remapping (design 8.3; docs/operations/SANDBOX.md, Project folder).
    const options = (info.json?.SecurityOptions ?? []).map(String);
    state.projectEngineOk = info.json?.OSType === "linux" && !options.some((o) => o.split(",").some((p) => p === "name=rootless" || p === "name=userns"));
    const image = await engineCall({ method: "GET", path: `${API}/images/${config.image}/json` });
    if (image.status !== 200 || !/^sha256:[0-9a-f]{64}$/.test(image.json?.Id ?? "")) { state.reason = `the sandbox image ${config.image} isn't built`; return; }
    state.imageId = image.json.Id;
    // R4 (b) on the template's own output: a template that breaks an invariant never serves.
    try {
      const limits = { memoryMb: Math.min(2048, config.ceilings.memoryMb), cpus: 1, pids: Math.min(256, config.ceilings.pids), workspaceMb: 64, commandTimeoutSeconds: 300 };
      const spec = { limits, tokenSha256: "0".repeat(64), egressCredential: "A".repeat(43), project: false };
      for (const id of ["ua-selfcheck", configuredAgentSandboxId("selfcheck")]) {
        assertSandboxInvariants(buildContainerBody(config, id, spec, state.imageId), { config, id, spec, imageId: state.imageId });
        assertNetworkBody(buildNetworkBody(config, id), buildNetworkBody(config, id), config, id);
      }
    } catch (error) {
      state.reason = `the guard's own template breaks a rule (${error.message})`;
      return;
    }
    state.serving = true;
    state.reason = "";
  }

  // Containers, networks and volumes labeled for this install (R7's list).
  async function listObjects() {
    const filters = JSON.stringify({ label: [`com.mindstone.install=${config.installId}`] });
    const containers = await engineCall({ method: "GET", path: `${API}/containers/json`, query: { all: "true", filters } });
    const networks = await engineCall({ method: "GET", path: `${API}/networks`, query: { filters } });
    const volumes = await engineCall({ method: "GET", path: `${API}/volumes`, query: { filters } });
    if (containers.status !== 200 || networks.status !== 200 || volumes.status !== 200) throw new GuardError("engine_error", "the engine's lists failed");
    const out = { containers: [], networks: [], volumes: [] };
    for (const c of containers.json ?? []) {
      if (!sandboxLabelsOk(c.Labels)) continue;
      known.sandbox.add(c.Id);
      out.containers.push({ engineId: c.Id, name: String(c.Names?.[0] ?? "").replace(/^\//, ""), state: c.State, labels: c.Labels ?? {} });
    }
    for (const n of networks.json ?? []) {
      if (!sandboxLabelsOk(n.Labels)) continue;
      known.sandbox.add(n.Id);
      const inspected = await engineCall({ method: "GET", path: `${API}/networks/${n.Id}` });
      const members = Object.keys(inspected.json?.Containers ?? {}).filter((m) => /^[0-9a-f]{64}$/.test(m));
      out.networks.push({ engineId: n.Id, name: n.Name, labels: n.Labels ?? {}, members });
    }
    for (const v of volumes.json?.Volumes ?? []) {
      if (!labelsOk(v.Labels)) continue;
      known.volume.add(v.Name);
      out.volumes.push({ name: v.Name, labels: v.Labels ?? {} });
    }
    listed.container = new Set(out.containers.map((c) => c.name));
    listed.network = new Set(out.networks.map((n) => n.name));
    listed.volume = new Set(out.volumes.map((v) => v.name));
    return out;
  }

  // R7: an object of this install and this id, read by inspect just before the act.
  async function inspectOwned(kind, engineId, id) {
    const response = await engineCall({ method: "GET", path: `${API}/${kind === "container" ? `containers/${engineId}/json` : `networks/${engineId}`}` });
    if (response.status === 404) return undefined;
    if (response.status !== 200) throw engineFail(response, `the ${kind} inspect`);
    const labels = kind === "container" ? response.json?.Config?.Labels : response.json?.Labels;
    if (!sandboxLabelsOk(labels, id)) throw new GuardError("not_this_install", `the ${kind} isn't this install's sandbox ${id ?? ""}`.trim());
    return response.json;
  }

  async function find(id) {
    const all = await listObjects();
    const container = all.containers.find((c) => c.labels["com.mindstone.sandbox.id"] === id);
    const network = all.networks.find((n) => n.labels["com.mindstone.sandbox.id"] === id);
    return { container, network };
  }

  // R5: this install's gateway and egress, found by label before every connect and disconnect, never kept.
  async function stackMember(role) {
    const filters = JSON.stringify({ label: [`com.mindstone.stack=${config.installId}`, `com.mindstone.stack.role=${role}`] });
    const response = await engineCall({ method: "GET", path: `${API}/containers/json`, query: { all: "true", filters } });
    if (response.status !== 200) throw engineFail(response, "the stack lookup");
    const matches = (response.json ?? []).filter((c) => c.Labels?.["com.mindstone.stack"] === config.installId && c.Labels?.["com.mindstone.stack.role"] === role);
    if (matches.length !== 1) throw new GuardError("stack_not_running", `${matches.length} running ${role} containers for this install`);
    known.stack.add(matches[0].Id);
    return matches[0].Id;
  }

  // Whether a stack container is attached to a network, from its own inspect: a network's inspect lists running
  // endpoints only, so a stopped gateway would read as detached and keep a network that's then deleted under it. A
  // container connected while stopped may not carry the network's id yet, so the network's name counts too.
  async function attached(container, networkId, networkName, role) {
    const response = await engineCall({ method: "GET", path: `${API}/containers/${container}/json` });
    if (response.status !== 200) throw engineFail(response, `the ${role} inspect`);
    return Object.entries(response.json?.NetworkSettings?.Networks ?? {}).some(([key, n]) => n?.NetworkID === networkId || key === networkName);
  }

  // Egress's IPv4 address on one sandbox network, and that network's subnet, exactly as the engine's inspect of that
  // network gives them: egress must be a member with one IPv4 address, the network must have exactly one IPv4 subnet,
  // and the address must be inside it. Anything else gives no address at all, never a guess (contract version 2).
  function egressOnNetwork(inspected, egressId) {
    const subnets = (inspected?.IPAM?.Config ?? []).map((c) => String(c?.Subnet ?? "")).filter((s) => IPV4_CIDR.test(s));
    if (subnets.length !== 1) return {};
    const raw = String(inspected?.Containers?.[egressId]?.IPv4Address ?? "");
    const address = raw.split("/")[0];
    if (!IPV4.test(address) || !inSubnet(address, subnets[0])) return {};
    return { egressAddress: address, networkSubnet: subnets[0] };
  }

  async function connectStack(networkId, networkName) {
    const gateway = await stackMember("gateway");
    const egress = await stackMember("egress");
    for (const [container, endpoint, role] of [[gateway, undefined, "gateway"], [egress, { Aliases: ["egress"] }, "egress"]]) {
      // The engine refuses to connect a container twice; one already attached is left as it is.
      if (await attached(container, networkId, networkName, role)) continue;
      const body = { Container: container, ...(endpoint ? { EndpointConfig: endpoint } : {}) };
      const response = await engineCall({ method: "POST", path: `${API}/networks/${networkId}/connect`, body });
      if (response.status !== 200) throw engineFail(response, "the connect");
    }
  }

  async function disconnectStack(networkId, networkName) {
    for (const role of ["gateway", "egress"]) {
      const container = await stackMember(role);
      if (!(await attached(container, networkId, networkName, role))) continue;
      const response = await engineCall({ method: "POST", path: `${API}/networks/${networkId}/disconnect`, body: { Container: container, Force: true } });
      if (response.status !== 200 && response.status !== 404) throw engineFail(response, "the disconnect");
    }
  }

  const calls = {
    async createNetwork({ id }) {
      const all = await listObjects();
      if (all.networks.length >= config.maxRunning) throw new GuardError("over_ceiling", `${all.networks.length} sandbox networks, and the host's ceiling is ${config.maxRunning}`);
      const body = buildNetworkBody(config, id);
      assertNetworkBody(body, buildNetworkBody(config, id), config, id);
      const response = await engineCall({ method: "POST", path: `${API}/networks/create`, body }, body);
      if (response.status !== 201 && response.status !== 200) throw engineFail(response, "the network create");
      known.sandbox.add(response.json.Id);
      return { networkId: response.json.Id };
    },
    async connect({ id }) {
      const { network } = await find(id);
      if (!network) throw new GuardError("not_found", `no network for ${id}`);
      await inspectOwned("network", network.engineId, id);
      await connectStack(network.engineId, network.name);
      // After the connect, egress's address on this network, read from the engine for this network only.
      const egress = await stackMember("egress");
      return egressOnNetwork(await inspectOwned("network", network.engineId, id), egress);
    },
    async disconnect({ id }) {
      const { network } = await find(id);
      if (!network) throw new GuardError("not_found", `no network for ${id}`);
      await inspectOwned("network", network.engineId, id);
      await disconnectStack(network.engineId, network.name);
      return {};
    },
    async createContainer({ id, spec }) {
      assertSpec(config, id, spec);
      if (spec.project === true && !state.projectEngineOk) throw new GuardError("project_not_allowed", "this engine isn't one a project folder is accepted on");
      const body = buildContainerBody(config, id, spec, state.imageId);
      assertSandboxBody(body, buildContainerBody(config, id, spec, state.imageId), { config, id, spec, imageId: state.imageId });
      const response = await engineCall({ method: "POST", path: `${API}/containers/create`, query: { name: sandboxName(config, id) }, body }, body);
      if (response.status !== 201 && response.status !== 200) throw engineFail(response, "the container create");
      known.sandbox.add(response.json.Id);
      // R6: a warning means a limit the engine dropped; the container is removed. An engine may send null for none.
      const warnings = response.json.Warnings ?? [];
      if (!Array.isArray(warnings) || warnings.length > 0) {
        const del = await engineCall({ method: "DELETE", path: `${API}/containers/${response.json.Id}`, query: { force: "true" } });
        if (![204, 404].includes(del.status)) throw engineFail(del, "removing the container the engine warned about");
        throw new GuardError("limits_not_enforced", `the engine warned: ${String(warnings).slice(0, 200)}`);
      }
      for (const [engineId, at] of unstarted) if (now() - at > START_WITHIN_MS) unstarted.delete(engineId);
      unstarted.set(response.json.Id, now());
      return { containerId: response.json.Id };
    },
    async start({ id }) {
      const { container } = await find(id);
      if (!container) throw new GuardError("not_found", `no container for ${id}`);
      const inspected = await inspectOwned("container", container.engineId, id);
      if (!inspected) throw new GuardError("not_found", `no container for ${id}`);
      // Contract version 3: a container starts only with the project folder the host approves now, for the agent it
      // approves it for, or with none: by its label, its mounts (the engine binds their sources again by path, whatever
      // is there now) and the host folder in its variables. A stopped container made for an approval since changed,
      // moved to another agent or withdrawn, or made before the label existed, is never started.
      const label = inspected.Config?.Labels?.[PROJECT_LABEL];
      const hostDir = (inspected.Config?.Env ?? []).map(String).find((line) => line.startsWith("SANDBOX_PROJECT_HOST_DIR="))?.slice("SANDBOX_PROJECT_HOST_DIR=".length);
      const mountKey = (m) => `${m?.Type}|${m?.Source}|${m?.Target}|${m?.ReadOnly === true}`;
      const wantMounts = isUserAgent(id) ? [] : [
        { Type: "volume", Source: `${config.project}_skill-files`, Target: "/skills", ReadOnly: true },
        ...(label !== "none" ? projectMounts(config) : []),
      ];
      const mountsOk = deepEqual((inspected.HostConfig?.Mounts ?? []).map(mountKey).sort(), wantMounts.map(mountKey).sort());
      const approved = mountsOk && (label === "none" ? hostDir === undefined : config.projectDir !== "" && id === config.projectAgentSandboxId && label === config.projectId && hostDir === config.projectDir);
      if (!approved) throw new GuardError("project_not_allowed", "the container was made for a project folder the host doesn't approve now");
      // Only what this guard just created, once: a stopped sandbox is created again, never restarted.
      const createdAt = unstarted.get(container.engineId);
      unstarted.delete(container.engineId);
      if (createdAt === undefined || now() - createdAt > START_WITHIN_MS) throw new GuardError("start_not_allowed", "start starts only a container this guard just created; a stopped sandbox is created again");
      const response = await engineCall({ method: "POST", path: `${API}/containers/${container.engineId}/start` });
      if (response.status !== 204 && response.status !== 304) throw engineFail(response, "the start");
      return {};
    },
    async remove({ id }) {
      const { container, network } = await find(id);
      if (container) unstarted.delete(container.engineId);
      if (container && await inspectOwned("container", container.engineId, id)) {
        const stop = await engineCall({ method: "POST", path: `${API}/containers/${container.engineId}/stop`, query: { t: "5" } });
        if (![204, 304, 404].includes(stop.status)) throw engineFail(stop, "the stop");
      }
      let inspected;
      if (network) inspected = await inspectOwned("network", network.engineId, id);
      if (network && inspected) await disconnectStack(network.engineId, network.name);
      if (container) {
        const del = await engineCall({ method: "DELETE", path: `${API}/containers/${container.engineId}`, query: { force: "true" } });
        if (![204, 404].includes(del.status)) throw engineFail(del, "the container delete");
      }
      if (network && inspected) {
        const del = await engineCall({ method: "DELETE", path: `${API}/networks/${network.engineId}` });
        if (![204, 404].includes(del.status)) throw engineFail(del, "the network delete");
      }
      return { removed: Boolean(container || network) };
    },
    async list() {
      const all = await listObjects();
      // Each network's egress address when this install's egress is running; none when it isn't.
      let egress;
      try { egress = await stackMember("egress"); } catch { egress = undefined; }
      if (egress) {
        for (const n of all.networks) {
          const inspected = await engineCall({ method: "GET", path: `${API}/networks/${n.engineId}` });
          if (inspected.status === 200) Object.assign(n, egressOnNetwork(inspected.json, egress));
        }
      }
      return all;
    },
    async removeOrphan({ kind, name }) {
      if (!listed[kind].has(name)) throw new GuardError("not_found", `${name} wasn't in the guard's last list`);
      const all = await listObjects();
      if (kind === "container") {
        const container = all.containers.find((c) => c.name === name);
        if (!container) return { removed: false };
        await inspectOwned("container", container.engineId);
        const del = await engineCall({ method: "DELETE", path: `${API}/containers/${container.engineId}`, query: { force: "true" } });
        if (![204, 404].includes(del.status)) throw engineFail(del, "the container delete");
        return { removed: del.status === 204 };
      }
      if (kind === "network") {
        const network = all.networks.find((n) => n.name === name);
        if (!network) return { removed: false };
        const inspected = await inspectOwned("network", network.engineId);
        if (!inspected) return { removed: false };
        await disconnectStack(network.engineId, network.name);
        const del = await engineCall({ method: "DELETE", path: `${API}/networks/${network.engineId}` });
        if (![204, 404].includes(del.status)) throw engineFail(del, "the network delete");
        return { removed: del.status === 204 };
      }
      const volume = all.volumes.find((v) => v.name === name);
      if (!volume) return { removed: false };
      const inspected = await engineCall({ method: "GET", path: `${API}/volumes/${name}` });
      if (inspected.status !== 200 || !labelsOk(inspected.json?.Labels)) throw new GuardError("not_this_install", `the volume ${name} isn't this install's`);
      const del = await engineCall({ method: "DELETE", path: `${API}/volumes/${name}` });
      if (![204, 404].includes(del.status)) throw engineFail(del, "the volume delete");
      return { removed: del.status === 204 };
    },
    async state() {
      return { serving: state.serving, ...(state.serving ? { imageId: state.imageId } : {}), ...(state.serving && config.projectDir !== "" ? { projectId: config.projectId } : {}), ...(state.reason ? { reason: state.reason.slice(0, 512) } : {}) };
    },
  };

  /** One call, as the manager sends it (already parsed). Never throws: every outcome is an answer. */
  async function handle(call) {
    const run = async () => {
      // The gateway and egress are found anew for every call (R5): no stack id outlives the call that found it.
      known.stack.clear();
      const valid = validateGuardCall(call);
      if (!valid.valid) return { ok: false, error: "invalid_call", detail: "the call isn't in the guard's schema" };
      if (call.call !== "state" && !state.serving) return { ok: false, error: "engine_unsupported", detail: state.reason.slice(0, 512) };
      try {
        return { ok: true, ...(await calls[call.call](call)) };
      } catch (error) {
        const code = error instanceof GuardError ? error.code : "engine_error";
        return { ok: false, error: code, detail: String(error.message ?? "").slice(0, 512) };
      }
    };
    const answer = await (queue = queue.then(run, run));
    const checked = validateGuardAnswer(answer);
    const final = checked.valid ? answer : { ok: false, error: "engine_error", detail: "the guard's answer didn't match its schema" };
    log(JSON.stringify({ guard: call?.call ?? "?", id: call?.id ?? null, ok: final.ok, ...(final.ok ? {} : { error: final.error }) }));
    return final;
  }

  return { start, handle, state, known };
}

/**
 * The guard's server on its Unix socket: POST /v1/call with one JSON call, nothing else. The socket is mode 0660 in
 * socketGid, the group only the guard and the manager have: it is made under a umask that gives it to the guard alone,
 * then given to the group, so no other user can connect at any moment.
 */
export function serveGuard(guard, socketPath, socketGid) {
  const server = createServer((req, res) => {
    const send = (status, answer) => { res.writeHead(status, { "content-type": "application/json" }); res.end(JSON.stringify(answer)); };
    if (req.url !== "/v1/call") { req.resume(); send(404, { ok: false, error: "invalid_call", detail: "not found" }); return; }
    if (req.method !== "POST") { req.resume(); send(405, { ok: false, error: "invalid_call", detail: "method not allowed" }); return; }
    if (!String(req.headers["content-type"] ?? "").startsWith("application/json")) { req.resume(); send(415, { ok: false, error: "invalid_call", detail: "not JSON" }); return; }
    const chunks = [];
    let size = 0;
    let over = false;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (over) return;
      if (size > GUARD_CALL_MAX_BYTES) {
        over = true;
        chunks.length = 0;
        res.on("finish", () => req.destroy());
        send(413, { ok: false, error: "invalid_call", detail: "too large" });
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", async () => {
      if (over) return;
      let call;
      try { call = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { send(400, { ok: false, error: "invalid_call", detail: "not JSON" }); return; }
      const answer = await guard.handle(call);
      send(answer.ok ? 200 : 422, answer);
    });
  });
  if (!/^[1-9][0-9]{0,9}$/.test(String(socketGid ?? ""))) throw new Error("the guard socket's group isn't set (MINDSTONE_GUARD_SOCKET_GID)");
  const gid = Number(socketGid);
  // An old socket is removed without following a link, and a missing one is fine.
  try { unlinkSync(socketPath); } catch (error) { if (error.code !== "ENOENT") throw error; }
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    const mask = process.umask(0o177);
    try {
      server.listen({ path: socketPath }, () => {
        try {
          // The guard's own socket, not a link put in its place, before and after it is given to the group.
          const before = lstatSync(socketPath);
          if (!before.isSocket() || before.uid !== process.getuid()) throw new Error("the path isn't the guard's own socket");
          lchownSync(socketPath, process.getuid(), gid);
          chmodSync(socketPath, 0o660);
          const after = lstatSync(socketPath);
          if (!after.isSocket() || after.ino !== before.ino || after.dev !== before.dev || after.gid !== gid || (after.mode & 0o777) !== 0o660) {
            throw new Error("the socket changed while it was given to its group");
          }
        } catch (error) {
          server.close();
          reject(new Error(`the guard socket can't be given to its group (${error.code ?? error.message})`));
          return;
        }
        resolve(server);
      });
    } finally {
      process.umask(mask);
    }
  });
}

// `node guard.mjs --probe`: print the engine socket's owner and group, for the installer (the guard's user).
async function main(argv) {
  const { config, problems } = loadGuardConfig();
  if (argv.includes("--probe")) {
    const info = statSync(config.engineSocket);
    process.stdout.write(`${JSON.stringify({ socket: config.engineSocket, uid: info.uid, gid: info.gid })}\n`);
    return;
  }
  const guard = createGuard({ config });
  if (problems.length > 0) {
    guard.state.reason = `the guard's environment is incomplete: ${problems.join(", ")}`;
  } else {
    try { await guard.start(); } catch (error) { guard.state.reason = `the engine can't be read (${error.message})`; }
  }
  await serveGuard(guard, config.listenSocket, config.socketGid);
  process.stdout.write(`${JSON.stringify({ guard: "started", serving: guard.state.serving, reason: guard.state.reason || undefined })}\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main(process.argv.slice(2)).catch((error) => { process.stderr.write(`sandbox-guard: ${error.message}\n`); process.exit(1); });
}

