// The sandbox contract (#396): the engine guard's call schema, the engine requests it may send, the validator both
// sides use, and the configured agents' id rule. No Docker, no network: every row drives the validator directly.
// Run by scripts/smoke-sandbox-contract.sh (npm run smoke:sandbox-contract).
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  ANNOTATION_KEYWORDS, CHECKED_KEYWORDS, ENGINE_REQUESTS_SCHEMA, GUARD_RPC_SCHEMA, assertSubset, compile,
  configuredAgentSandboxId, validateEngineRequest, validateGuardAnswer, validateGuardCall,
} from "../sandbox/control/contract.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
let failed = 0;
let rows = 0;
const ok = (row, what) => { rows += 1; console.log(`ok ${row} ${what}`); };
const fail = (row, what, detail) => { rows += 1; failed += 1; console.log(`FAIL ${row} ${what}${detail ? `: ${detail}` : ""}`); };
const clone = (value) => structuredClone(value);
const brief = (result) => result.errors.slice(0, 3).map((e) => `${e.at} ${e.rule}`).join("; ");

function expectValid(row, what, validate, value) {
  const result = validate(value);
  if (result.valid) ok(row, what);
  else fail(row, what, `refused (${brief(result)})`);
}
function expectRefused(row, what, validate, value) {
  const result = validate(value);
  if (!result.valid) ok(row, what);
  else fail(row, what, "accepted");
}
// Which of a schema's top-level oneOf branches a value matches (their $ref names).
function branches(schema, value) {
  return schema.oneOf.map((b) => b.$ref.slice("#/$defs/".length)).filter((name) => compile(schema, name)(value).valid);
}

// --- Fixtures, written here independently of any guard or manager code. ---
const INSTALL = "0123456789abcdef0123456789abcdef";
const IMAGE = `sha256:${"a".repeat(64)}`;
const TOKEN = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
const CRED = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
const UA = "ua-k3x9q2m8p1z7";
const CA = "ca-43649dd6642d69aa4a9d";
const PA = "ca-8b7bf71d41eeef49e327";
const EID = "e".repeat(64);
const net = (id) => `mindstone-sbx-${id}`;
const labels = (id, limits, project = "none") => ({
  "com.mindstone.sandbox": "1",
  "com.mindstone.install": INSTALL,
  "com.mindstone.sandbox.id": id,
  "com.mindstone.sandbox.token": TOKEN,
  "com.mindstone.sandbox.image": IMAGE,
  "com.mindstone.sandbox.limits": JSON.stringify(limits),
  "com.mindstone.sandbox.project": project,
});
const hostConfig = (id, { memoryMb, cpus, pids, workspaceMb }, uid = 1000) => ({
  Init: true,
  ReadonlyRootfs: true,
  Privileged: false,
  CapDrop: ["ALL"],
  SecurityOpt: ["no-new-privileges:true"],
  IpcMode: "private",
  CgroupnsMode: "private",
  RestartPolicy: { Name: "no" },
  NetworkMode: net(id),
  Memory: memoryMb * 1048576,
  MemorySwap: memoryMb * 1048576,
  NanoCpus: cpus * 1000000000,
  PidsLimit: pids,
  Tmpfs: {
    "/workspace": `rw,exec,nosuid,nodev,size=${workspaceMb}m,uid=${uid},gid=${uid},mode=0755`,
    "/tmp": "rw,noexec,nosuid,nodev,size=512m,mode=1777",
  },
});
const baseEnv = (dflt, max, id) => [
  `SANDBOX_TOKEN_SHA256=${TOKEN}`,
  `SANDBOX_DEFAULT_TIMEOUT_SECONDS=${dflt}`,
  `SANDBOX_MAX_TIMEOUT_SECONDS=${max}`,
  "MINDSTONE_SANDBOX_EGRESS_PROXY=http://egress:3128",
  `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${CRED}`,
  `MINDSTONE_SANDBOX_ID=${id}`,
];
const networking = (id) => ({ EndpointsConfig: { [net(id)]: { Aliases: [`sbx-${id}`] } } });
const SKILLS = { Type: "volume", Source: "mindstone_skill-files", Target: "/skills", ReadOnly: true };

const uaLimits = { memoryMb: 2048, cpus: 1, pids: 256, workspaceMb: 1024, commandTimeoutSeconds: 300 };
const UA_BODY = {
  Image: IMAGE, User: "1000:1000", Hostname: "sandbox", Env: baseEnv(300, 300, UA), Labels: labels(UA, uaLimits),
  HostConfig: hostConfig(UA, uaLimits), NetworkingConfig: networking(UA),
};
const caLimits = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 1024, commandTimeoutSeconds: 1800 };
const CA_BODY = {
  Image: IMAGE, User: "1000:1000", Hostname: "sandbox", Env: baseEnv(300, 1800, CA), Labels: labels(CA, caLimits),
  HostConfig: { ...hostConfig(CA, caLimits), Mounts: [SKILLS] }, NetworkingConfig: networking(CA),
};
const paLimits = { memoryMb: 2048, cpus: 2, pids: 512, workspaceMb: 64, commandTimeoutSeconds: 1800 };
const PA_BODY = {
  Image: IMAGE, User: "1001:1001", Hostname: "sandbox",
  Env: [
    ...baseEnv(300, 1800, PA),
    "SANDBOX_PROJECT_DIR=/workspace/project",
    "SANDBOX_SCRATCH_DIR=/scratch",
    "SANDBOX_PROJECT_HOST_DIR=/home/dev/game",
    "SANDBOX_PROJECT_EXPECT=native-linux:2049:131074",
  ],
  Labels: labels(PA, paLimits, "native-linux:2049:131074"),
  HostConfig: {
    ...hostConfig(PA, paLimits, 1001),
    Tmpfs: {
      "/workspace": "rw,exec,nosuid,nodev,size=64m,uid=1001,gid=1001,mode=0755",
      "/tmp": "rw,noexec,nosuid,nodev,size=512m,mode=1777",
      "/scratch": "rw,exec,nosuid,nodev,size=1024m,uid=1001,gid=1001,mode=0700",
    },
    Mounts: [
      SKILLS,
      { Type: "bind", Source: "/home/dev/game", Target: "/workspace/project", ReadOnly: false, BindOptions: { CreateMountpoint: false } },
      { Type: "bind", Source: "/home/dev/game/.git", Target: "/workspace/project/.git", ReadOnly: true, BindOptions: { CreateMountpoint: false } },
    ],
  },
  NetworkingConfig: networking(PA),
};
const NET_BODY = {
  Name: net(UA), Driver: "bridge", Internal: true, EnableIPv6: false,
  Labels: { "com.mindstone.sandbox": "1", "com.mindstone.install": INSTALL, "com.mindstone.sandbox.id": UA },
};
const installFilter = JSON.stringify({ label: [`com.mindstone.install=${INSTALL}`] });
const stackFilter = (role) => JSON.stringify({ label: [`com.mindstone.stack=${INSTALL}`, `com.mindstone.stack.role=${role}`] });
const create = (body, id) => ({ method: "POST", path: "/v1.47/containers/create", query: { name: net(id) }, body });

const ENGINE_OK = {
  version: [{ method: "GET", path: "/v1.47/version" }],
  info: [{ method: "GET", path: "/v1.47/info" }],
  imageInspect: [{ method: "GET", path: "/v1.47/images/mindstone-agent-sandbox:latest/json" }],
  containerList: [{ method: "GET", path: "/v1.47/containers/json", query: { all: "true", filters: installFilter } }],
  stackLookup: [
    { method: "GET", path: "/v1.47/containers/json", query: { all: "true", filters: stackFilter("gateway") } },
    { method: "GET", path: "/v1.47/containers/json", query: { all: "true", filters: stackFilter("egress") } },
  ],
  networkList: [{ method: "GET", path: "/v1.47/networks", query: { filters: installFilter } }],
  volumeList: [{ method: "GET", path: "/v1.47/volumes", query: { filters: installFilter } }],
  containerInspect: [{ method: "GET", path: `/v1.47/containers/${EID}/json` }],
  networkInspect: [{ method: "GET", path: `/v1.47/networks/${EID}` }],
  volumeInspect: [{ method: "GET", path: "/v1.47/volumes/mindstone-sbx-orphan-test" }],
  networkCreate: [
    { method: "POST", path: "/v1.47/networks/create", body: NET_BODY },
    { method: "POST", path: "/v1.47/networks/create", body: { ...NET_BODY, Options: { "com.docker.network.bridge.inhibit_ipv4": "true" } } },
  ],
  networkConnect: [
    { method: "POST", path: `/v1.47/networks/${EID}/connect`, body: { Container: EID } },
    { method: "POST", path: `/v1.47/networks/${EID}/connect`, body: { Container: EID, EndpointConfig: { Aliases: ["egress"] } } },
  ],
  networkDisconnect: [{ method: "POST", path: `/v1.47/networks/${EID}/disconnect`, body: { Container: EID, Force: true } }],
  containerCreate: [create(UA_BODY, UA), create(CA_BODY, CA), create(PA_BODY, PA)],
  containerStart: [{ method: "POST", path: `/v1.47/containers/${EID}/start` }],
  containerStop: [{ method: "POST", path: `/v1.47/containers/${EID}/stop`, query: { t: "5" } }],
  containerDelete: [{ method: "DELETE", path: `/v1.47/containers/${EID}`, query: { force: "true" } }],
  networkDelete: [{ method: "DELETE", path: `/v1.47/networks/${EID}` }],
  volumeDelete: [{ method: "DELETE", path: "/v1.47/volumes/mindstone-sbx-orphan-test" }],
};

// --- C1: the schemas stay inside the validator's subset, and a keyword outside it is refused at load. ---
try { assertSubset(GUARD_RPC_SCHEMA); assertSubset(ENGINE_REQUESTS_SCHEMA); ok("C1", "both schemas use only keywords the validator checks"); }
catch (error) { fail("C1", "both schemas use only keywords the validator checks", error.message); }
for (const [keyword, value] of [["format", "uri"], ["patternProperties", {}], ["uniqueItems", true], ["if", {}], ["not", {}], ["anyOf", [{}]], ["dependentRequired", {}], ["exclusiveMinimum", 0], ["unevaluatedProperties", false]]) {
  try { assertSubset({ type: "object", [keyword]: value }); fail("C1", `a schema using ${keyword} is refused at load`, "accepted"); }
  catch { ok("C1", `a schema using ${keyword} is refused at load`); }
}
for (const [what, schema] of [["an external $ref", { $ref: "https://example.com/s.json" }], ["an unknown type", { type: "int" }]]) {
  try { assertSubset(schema); fail("C1", `${what} is refused at load`, "accepted"); }
  catch { ok("C1", `${what} is refused at load`); }
}
for (const [what, schema] of [
  ["a $ref to #/$defs/constructor", { $ref: "#/$defs/constructor", $defs: {} }],
  ["a $ref to #/$defs/__proto__", { $ref: "#/$defs/__proto__", $defs: {} }],
  ["a $ref that doesn't resolve", { type: "object", properties: { a: { $ref: "#/$defs/missing" } }, $defs: {} }],
  ["maxLength given as a string", { type: "string", maxLength: "4" }],
  ["a negative minItems", { type: "array", minItems: -1 }],
  ["minimum given as null", { type: "integer", minimum: null }],
  ["required given as a string", { type: "object", required: "id" }],
  ["an empty enum", { enum: [] }],
  ["a pattern that isn't a string", { type: "string", pattern: 5 }],
  ["a $ref that isn't a string", { $ref: ["#/$defs/a"], $defs: { a: {} } }],
]) {
  try { compile(schema); fail("C1", `${what} is refused at load`, "accepted"); }
  catch { ok("C1", `${what} is refused at load`); }
}
// The sandbox id rule is written in several places in the schemas; every copy must end with the same rule.
const ID_RULE = "(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})";
const idCopies = [
  GUARD_RPC_SCHEMA.$defs.sandboxId.pattern,
  ENGINE_REQUESTS_SCHEMA.$defs.sandboxName.pattern,
  ENGINE_REQUESTS_SCHEMA.$defs.networkLabels.properties["com.mindstone.sandbox.id"].pattern,
  ENGINE_REQUESTS_SCHEMA.$defs.containerShape.properties.Labels.properties["com.mindstone.sandbox.id"].pattern,
  ENGINE_REQUESTS_SCHEMA.$defs.containerShape.properties.NetworkingConfig.properties.EndpointsConfig.additionalProperties.properties.Aliases.items.pattern,
];
const differ = idCopies.filter((pattern) => !pattern.endsWith(`${ID_RULE}$`));
if (differ.length === 0) ok("C1", `every copy of the sandbox id rule ends with ${ID_RULE}`);
else fail("C1", `every copy of the sandbox id rule ends with ${ID_RULE}`, differ.join(" "));
if (Object.isFrozen(ENGINE_REQUESTS_SCHEMA.$defs.hostConfig.properties) && Object.isFrozen(GUARD_RPC_SCHEMA.$defs.spec)) ok("C1", "the loaded schemas are frozen");
else fail("C1", "the loaded schemas are frozen");
if (CHECKED_KEYWORDS.some((k) => ANNOTATION_KEYWORDS.includes(k))) fail("C1", "no keyword is both checked and an annotation");
else ok("C1", "no keyword is both checked and an annotation");

// --- C2: every example call validates, and together they cover every call. ---
const covered = new Set();
for (const example of GUARD_RPC_SCHEMA.examples) {
  expectValid("C2", `example ${example.call}${example.id ? ` ${example.id}` : ""} validates`, validateGuardCall, example);
  for (const name of branches(GUARD_RPC_SCHEMA, example)) covered.add(name);
}
const calls = GUARD_RPC_SCHEMA.oneOf.map((b) => b.$ref.slice("#/$defs/".length));
const uncovered = calls.filter((c) => !covered.has(c));
if (uncovered.length === 0) ok("C2", "the examples cover every call"); else fail("C2", "the examples cover every call", uncovered.join(", "));

// --- C3: calls outside the schema are refused. ---
const spec = clone(GUARD_RPC_SCHEMA.examples.find((e) => e.call === "createContainer").spec);
const withSpec = (change) => { const s = clone(spec); change(s); return { call: "createContainer", id: UA, spec: s }; };
const C3 = [
  ["an unknown call", { call: "exec", id: UA }],
  ["a call with an extra key", { call: "start", id: UA, image: "alpine" }],
  ["a call with no id", { call: "start" }],
  ["list with an id", { call: "list", id: UA }],
  ["state with an extra key", { call: "state", verbose: true }],
  ["a ua- id of 41 characters", { call: "start", id: `ua-${"a".repeat(38)}` }],
  ["a ua- id in upper case", { call: "start", id: "ua-ABC" }],
  ["a bare ua- prefix", { call: "start", id: "ua-" }],
  ["a ca- id of 19 hex characters", { call: "start", id: `ca-${"a".repeat(19)}` }],
  ["a ca- id in upper-case hex", { call: "start", id: `ca-${"A".repeat(20)}` }],
  ["an id with another prefix", { call: "start", id: "sbx-abc" }],
  ["an id with a path", { call: "start", id: "ua-abc/../x" }],
  ["createContainer without a spec", { call: "createContainer", id: UA }],
  ["a spec with an image", withSpec((s) => { s.image = "alpine"; })],
  ["a spec with a mount", withSpec((s) => { s.mounts = ["/:/host"]; })],
  ["a spec with no project flag", withSpec((s) => { delete s.project; })],
  ["a 65-character token hash", withSpec((s) => { s.tokenSha256 += "0"; })],
  ["an upper-case token hash", withSpec((s) => { s.tokenSha256 = s.tokenSha256.toUpperCase(); })],
  ["a 42-character credential", withSpec((s) => { s.egressCredential = s.egressCredential.slice(1); })],
  ["a credential with padding", withSpec((s) => { s.egressCredential = `${s.egressCredential.slice(1)}=`; })],
  ["a fractional CPU limit", withSpec((s) => { s.limits.cpus = 1.5; })],
  ["a memory limit as a string", withSpec((s) => { s.limits.memoryMb = "2048"; })],
  ["a command timeout above 1800", withSpec((s) => { s.limits.commandTimeoutSeconds = 1801; })],
  ["a memory limit under 1024", withSpec((s) => { s.limits.memoryMb = 512; })],
  ["an extra limit", withSpec((s) => { s.limits.swapMb = 0; })],
  ["a missing limit", withSpec((s) => { delete s.limits.pids; })],
  ["removeOrphan of an image", { call: "removeOrphan", kind: "image", name: "alpine" }],
  ["removeOrphan with a path for a name", { call: "removeOrphan", kind: "volume", name: "../etc" }],
  ["a call that isn't an object", ["start", UA]],
];
for (const [what, value] of C3) expectRefused("C3", `${what} is refused`, validateGuardCall, value);

// --- C4: every allowed engine request validates, matches exactly its own entry, and every entry is covered. ---
const engineNames = ENGINE_REQUESTS_SCHEMA.oneOf.map((b) => b.$ref.slice("#/$defs/".length));
for (const name of engineNames) {
  const fixtures = ENGINE_OK[name] ?? [];
  if (fixtures.length === 0) { fail("C4", `engine request ${name} has a fixture`, "none"); continue; }
  fixtures.forEach((request, i) => {
    const matched = branches(ENGINE_REQUESTS_SCHEMA, request);
    if (matched.length === 1 && matched[0] === name && validateEngineRequest(request).valid) ok("C4", `engine request ${name} #${i + 1} is allowed, as ${name} only`);
    else fail("C4", `engine request ${name} #${i + 1} is allowed, as ${name} only`, `matched [${matched.join(", ")}]`);
  });
}
const extra = Object.keys(ENGINE_OK).filter((n) => !engineNames.includes(n));
if (extra.length === 0) ok("C4", "every fixture names a schema entry"); else fail("C4", "every fixture names a schema entry", extra.join(", "));

// --- C5: engine requests outside the schema are refused (the mutants the design names, R4, R4b, R4c). ---
const body = (base, change) => { const b = clone(base); change(b); return b; };
// Rows on the shape every sandbox shares change a configured agent's body: a User agent's body is refused for more
// (any mount, a sixth variable, another uid), which would refuse a row for the wrong reason.
const shape = (change) => create(body(CA_BODY, change), CA);
const host = (change) => shape((b) => change(b.HostConfig));
const pa = (change) => create(body(PA_BODY, change), PA);
const uaBody = (change) => create(body(UA_BODY, change), UA);
const netCreate = (change) => ({ method: "POST", path: "/v1.47/networks/create", body: body(NET_BODY, change) });
const C5 = [
  ["R4c a request to /system/df", { method: "GET", path: "/v1.47/system/df" }],
  ["R4c exec create", { method: "POST", path: `/v1.47/containers/${EID}/exec`, body: { Cmd: ["sh"] } }],
  ["R4c exec start", { method: "POST", path: `/v1.47/exec/${EID}/start`, body: {} }],
  ["R4c attach", { method: "POST", path: `/v1.47/containers/${EID}/attach` }],
  ["R4c archive", { method: "GET", path: `/v1.47/containers/${EID}/archive`, query: { path: "/" } }],
  ["R4c commit", { method: "POST", path: "/v1.47/commit", query: { container: EID } }],
  ["R4c update", { method: "POST", path: `/v1.47/containers/${EID}/update`, body: { Memory: 0 } }],
  ["R4c build", { method: "POST", path: "/v1.47/build" }],
  ["R4c an image pull", { method: "POST", path: "/v1.47/images/create", query: { fromImage: "alpine" } }],
  ["R4c a plugin install", { method: "POST", path: "/v1.47/plugins/pull" }],
  ["R4c swarm init", { method: "POST", path: "/v1.47/swarm/init" }],
  ["R4c another API version", { method: "GET", path: "/v1.41/version" }],
  ["R4c the container list without all", { method: "GET", path: "/v1.47/containers/json", query: { filters: installFilter } }],
  ["R4c the container list without the label filter", { method: "GET", path: "/v1.47/containers/json", query: { all: "true" } }],
  ["R4c the container list with another label", { method: "GET", path: "/v1.47/containers/json", query: { all: "true", filters: JSON.stringify({ label: ["com.example=1"] }) } }],
  ["R4c the network list without the label filter", { method: "GET", path: "/v1.47/networks" }],
  ["R4c the volume list with an extra filter", { method: "GET", path: "/v1.47/volumes", query: { filters: installFilter, dangling: "true" } }],
  ["R4c a stack lookup for another role", { method: "GET", path: "/v1.47/containers/json", query: { all: "true", filters: stackFilter("console") } }],
  ["R4c inspect by name", { method: "GET", path: `/v1.47/containers/${net(UA)}/json` }],
  ["R4c a network inspect by name", { method: "GET", path: `/v1.47/networks/${net(UA)}` }],
  ["R4c connect with IPAMConfig", { method: "POST", path: `/v1.47/networks/${EID}/connect`, body: { Container: EID, EndpointConfig: { Aliases: ["egress"], IPAMConfig: { IPv4Address: "10.0.0.2" } } } }],
  ["R4c connect with another alias", { method: "POST", path: `/v1.47/networks/${EID}/connect`, body: { Container: EID, EndpointConfig: { Aliases: ["gateway"] } } }],
  ["R4c connect by container name", { method: "POST", path: `/v1.47/networks/${EID}/connect`, body: { Container: "mindstone-console-1" } }],
  ["R4c disconnect without Force", { method: "POST", path: `/v1.47/networks/${EID}/disconnect`, body: { Container: EID, Force: false } }],
  ["R4c start with a body", { method: "POST", path: `/v1.47/containers/${EID}/start`, body: {} }],
  ["R4c stop with a signal", { method: "POST", path: `/v1.47/containers/${EID}/stop`, query: { t: "5", signal: "SIGKILL" } }],
  ["R4c stop with another timeout", { method: "POST", path: `/v1.47/containers/${EID}/stop`, query: { t: "0" } }],
  ["R4c delete with link", { method: "DELETE", path: `/v1.47/containers/${EID}`, query: { force: "true", link: "true" } }],
  ["R4c delete with volumes", { method: "DELETE", path: `/v1.47/containers/${EID}`, query: { force: "true", v: "true" } }],
  ["R4c a volume delete with force", { method: "DELETE", path: "/v1.47/volumes/mindstone-sbx-orphan-test", query: { force: "true" } }],
  ["R4c create under another name", { ...shape(() => {}), query: { name: "mindstone-console" } }],
  ["R4b Internal false", netCreate((b) => { b.Internal = false; })],
  ["R4b Internal absent", netCreate((b) => { delete b.Internal; })],
  ["R4b IPv6 on", netCreate((b) => { b.EnableIPv6 = true; })],
  ["R4b EnableIPv4 set", netCreate((b) => { b.EnableIPv4 = true; })],
  ["R4b an IPAM subnet", netCreate((b) => { b.IPAM = { Config: [{ Subnet: "192.168.1.0/24" }] }; })],
  ["R4b an extra Options entry", netCreate((b) => { b.Options = { "com.docker.network.bridge.inhibit_ipv4": "true", "com.docker.network.bridge.enable_ip_masquerade": "true" }; })],
  ["R4b another driver", netCreate((b) => { b.Driver = "macvlan"; })],
  ["R4b Attachable", netCreate((b) => { b.Attachable = true; })],
  ["R4b a network with another name", netCreate((b) => { b.Name = "host"; })],
  ["R4b a network without its labels", netCreate((b) => { delete b.Labels["com.mindstone.install"]; })],
  ["R4 Binds", host((h) => { h.Binds = ["/:/host"]; })],
  ["R4 VolumeDriver", host((h) => { h.VolumeDriver = "local"; })],
  ["R4 a volume mount with VolumeOptions", host((h) => { h.Mounts = [{ ...SKILLS, VolumeOptions: { DriverConfig: { Name: "local", Options: { type: "none", o: "bind", device: "/" } } } }]; })],
  ["R4 a writable skill-files mount", host((h) => { h.Mounts = [{ ...SKILLS, ReadOnly: false }]; })],
  ["R4 a bind that creates its mount point", host((h) => { h.Mounts = [{ Type: "bind", Source: "/home/dev/game", Target: "/workspace/project", ReadOnly: false, BindOptions: { CreateMountpoint: true } }]; })],
  ["R4 a bind to another target", host((h) => { h.Mounts = [{ Type: "bind", Source: "/", Target: "/host", ReadOnly: true, BindOptions: { CreateMountpoint: false } }]; })],
  ["R4 MaskedPaths empty", host((h) => { h.MaskedPaths = []; })],
  ["R4 ReadonlyPaths empty", host((h) => { h.ReadonlyPaths = []; })],
  ["R4 GroupAdd 0", host((h) => { h.GroupAdd = ["0"]; })],
  ["R4 GroupAdd 1000", host((h) => { h.GroupAdd = ["1000"]; })],
  ["R4 OomKillDisable", host((h) => { h.OomKillDisable = true; })],
  ["R4 Privileged", host((h) => { h.Privileged = true; })],
  ["R4 CapAdd", host((h) => { h.CapAdd = ["SYS_ADMIN"]; })],
  ["R4 CapDrop emptied", host((h) => { h.CapDrop = []; })],
  ["R4 a device", host((h) => { h.Devices = [{ PathOnHost: "/dev/kmsg", PathInContainer: "/dev/kmsg", CgroupPermissions: "r" }]; })],
  ["R4 seccomp unconfined", host((h) => { h.SecurityOpt = ["seccomp=unconfined", "no-new-privileges:true"]; })],
  ["R4 apparmor unconfined", host((h) => { h.SecurityOpt = ["no-new-privileges:true", "apparmor=unconfined"]; })],
  ["R4 PidMode host", host((h) => { h.PidMode = "host"; })],
  ["R4 IpcMode host", host((h) => { h.IpcMode = "host"; })],
  ["R4 IpcMode empty", host((h) => { h.IpcMode = ""; })],
  ["R4 IpcMode absent", host((h) => { delete h.IpcMode; })],
  ["R4 UsernsMode host", host((h) => { h.UsernsMode = "host"; })],
  ["R4 UTSMode host", host((h) => { h.UTSMode = "host"; })],
  ["R4 CgroupnsMode host", host((h) => { h.CgroupnsMode = "host"; })],
  ["R4 NetworkMode host", host((h) => { h.NetworkMode = "host"; })],
  ["R4 NetworkMode another container", host((h) => { h.NetworkMode = `container:${EID}`; })],
  ["R4 Sysctls", host((h) => { h.Sysctls = { "net.ipv4.ip_forward": "1" }; })],
  ["R4 a runtime name with a path", host((h) => { h.Runtime = "/usr/bin/runc"; })],
  ["R4 ReadonlyRootfs false", host((h) => { h.ReadonlyRootfs = false; })],
  ["R4 Init false", host((h) => { h.Init = false; })],
  ["R4 a restart policy", host((h) => { h.RestartPolicy = { Name: "always" }; })],
  ["R4 a restart policy with retries", host((h) => { h.RestartPolicy = { Name: "no", MaximumRetryCount: 3 }; })],
  ["R4 no memory limit", host((h) => { h.Memory = 0; })],
  ["R4 no pids limit", host((h) => { h.PidsLimit = -1; })],
  ["R4 ShmSize", host((h) => { h.ShmSize = 8589934592; })],
  ["R4 PortBindings", host((h) => { h.PortBindings = { "8080/tcp": [{ HostPort: "8080" }] }; })],
  ["R4 ExtraHosts", host((h) => { h.ExtraHosts = ["host.docker.internal:host-gateway"]; })],
  ["R4 CgroupParent", host((h) => { h.CgroupParent = "/"; })],
  ["R4 an executable /tmp", host((h) => { h.Tmpfs["/tmp"] = "rw,exec,nosuid,nodev,size=512m,mode=1777"; })],
  ["R4 a suid /workspace", host((h) => { h.Tmpfs["/workspace"] = "rw,exec,nodev,size=1024m,uid=1000,gid=1000,mode=0755"; })],
  ["R4 a root-owned /workspace", host((h) => { h.Tmpfs["/workspace"] = "rw,exec,nosuid,nodev,size=1024m,uid=0,gid=0,mode=0755"; })],
  ["R4 an extra tmpfs", host((h) => { h.Tmpfs["/run"] = "rw,size=64m"; })],
  ["R4 Env gains NODE_OPTIONS", shape((b) => { b.Env.push("NODE_OPTIONS=--require=/workspace/x.js"); })],
  ["R4 Env gains LD_PRELOAD", shape((b) => { b.Env.push("LD_PRELOAD=/workspace/x.so"); })],
  ["R4 another egress proxy", shape((b) => { b.Env[3] = "MINDSTONE_SANDBOX_EGRESS_PROXY=http://attacker:3128"; })],
  ["R4 User root", shape((b) => { b.User = "root"; })],
  ["R4 User 0:0", shape((b) => { b.User = "0:0"; })],
  ["R4 User without a group", shape((b) => { b.User = "1000"; })],
  ["R4 Entrypoint", shape((b) => { b.Entrypoint = ["sh", "-c"]; })],
  ["R4 Cmd", shape((b) => { b.Cmd = ["sleep", "infinity"]; })],
  ["R4 top-level Volumes", shape((b) => { b.Volumes = { "/data": {} }; })],
  ["R4 an image by name", shape((b) => { b.Image = "alpine:latest"; })],
  ["R4 ExposedPorts", shape((b) => { b.ExposedPorts = { "22/tcp": {} }; })],
  ["R4 Healthcheck", shape((b) => { b.Healthcheck = { Test: ["CMD", "sh"] }; })],
  ["R4 another hostname", shape((b) => { b.Hostname = "gateway"; })],
  // The second endpoint is well formed on its own (a sandbox name and its alias), so only the one-network rule refuses it.
  // Rows on the endpoints use names of the body's own kind (configured), so the kind rule doesn't refuse them first.
  ["R4 a second network", shape((b) => { b.NetworkingConfig.EndpointsConfig[net(PA)] = { Aliases: [`sbx-${PA}`] }; })],
  ["R4 an endpoint on a network that isn't named as a sandbox network", shape((b) => { b.NetworkingConfig.EndpointsConfig = { [`App-sbx-${CA}`]: { Aliases: [`sbx-${CA}`] } }; })],
  ["R4 an endpoint on another network", shape((b) => { b.NetworkingConfig.EndpointsConfig = { mindstone_app: { Aliases: [`sbx-${CA}`] } }; })],
  ["R4 no endpoint", shape((b) => { b.NetworkingConfig.EndpointsConfig = {}; })],
  ["R4 a second alias", shape((b) => { b.NetworkingConfig.EndpointsConfig[net(CA)].Aliases.push(`sbx-${PA}`); })],
  ["R4 no alias", shape((b) => { b.NetworkingConfig.EndpointsConfig[net(CA)].Aliases = []; })],
  ["R4 the egress alias taken by a sandbox", shape((b) => { b.NetworkingConfig.EndpointsConfig[net(CA)].Aliases = ["egress"]; })],
  ["R4 an endpoint with IPAMConfig", shape((b) => { b.NetworkingConfig.EndpointsConfig[net(CA)].IPAMConfig = { IPv4Address: "10.0.0.9" }; })],
  ["R4 Env of four variables", shape((b) => { b.Env = b.Env.slice(0, 4); })],
  ["R4 ten variables", shape((b) => { b.Env = [...b.Env, "SANDBOX_PROJECT_DIR=/workspace/project", "SANDBOX_SCRATCH_DIR=/scratch", "SANDBOX_PROJECT_HOST_DIR=/a", "SANDBOX_PROJECT_EXPECT=vm:1:1", "SANDBOX_PROJECT_DIR=/workspace/project"]; })],
  ["R4 an empty Mounts list", host((h) => { h.Mounts = []; })],
  ["R4 a writable .git bind", pa((b) => { b.HostConfig.Mounts[2].ReadOnly = false; })],
  ["R4 a read-only bind over another project target", pa((b) => { Object.assign(b.HostConfig.Mounts[1], { Target: "/workspace/project/src", ReadOnly: true }); })],
  ["R4 a .git bind whose source isn't a .git", pa((b) => { b.HostConfig.Mounts[2].Source = "/home/dev/other"; })],
  ["R4 a ca- label on a ua- network with the project bind", pa((b) => { b.HostConfig.NetworkMode = net(UA); b.NetworkingConfig = networking(UA); })],
  ["R4 a ua- label on a ca- network", uaBody((b) => { b.HostConfig.NetworkMode = net(CA); b.NetworkingConfig = networking(CA); })],
  // Each kind rule alone: one place at a time, so dropping any one pattern fails its own row.
  ["R4 a ca- sandbox whose NetworkMode is a ua- network", pa((b) => { b.HostConfig.NetworkMode = net(UA); })],
  ["R4 a ca- sandbox whose endpoint is a ua- network", pa((b) => { b.NetworkingConfig.EndpointsConfig = { [net(UA)]: { Aliases: [`sbx-${PA}`] } }; })],
  ["R4 a ca- sandbox under a ua- alias", pa((b) => { b.NetworkingConfig.EndpointsConfig[net(PA)].Aliases = [`sbx-${UA}`]; })],
  ["R4 a ua- sandbox whose NetworkMode is a ca- network", uaBody((b) => { b.HostConfig.NetworkMode = net(CA); })],
  ["R4 a ua- sandbox whose endpoint is a ca- network", uaBody((b) => { b.NetworkingConfig.EndpointsConfig = { [net(CA)]: { Aliases: [`sbx-${UA}`] } }; })],
  ["R4 a ua- sandbox under a ca- alias", uaBody((b) => { b.NetworkingConfig.EndpointsConfig[net(UA)].Aliases = [`sbx-${CA}`]; })],
  ["R4 a ua- body created under a configured agent's name", { ...uaBody(() => {}), query: { name: net(CA) } }],
  ["R4 a ca- body with the project bind created under a User agent's name", { ...pa(() => {}), query: { name: net(UA) } }],
  ["R4 a ua- sandbox with the skills mount", uaBody((b) => { b.HostConfig.Mounts = [SKILLS]; })],
  ["R4 a ua- sandbox with the project bind", uaBody((b) => { b.HostConfig.Mounts = [PA_BODY.HostConfig.Mounts[1]]; })],
  ["R4 a ua- sandbox with /scratch", uaBody((b) => { b.HostConfig.Tmpfs["/scratch"] = PA_BODY.HostConfig.Tmpfs["/scratch"]; })],
  ["R4 a ua- sandbox as another user", uaBody((b) => { b.User = "1001:1001"; })],
  ["R4 a ua- sandbox with the project variables", uaBody((b) => { b.Env[4] = "SANDBOX_PROJECT_DIR=/workspace/project"; })],
  ["R4 an extra label", shape((b) => { b.Labels["com.docker.compose.project"] = "mindstone"; })],
  ["R4 a missing label", shape((b) => { delete b.Labels["com.mindstone.sandbox.token"]; })],
  ["R4 limits label with a leading zero", shape((b) => { b.Labels["com.mindstone.sandbox.limits"] = b.Labels["com.mindstone.sandbox.limits"].replace("\"cpus\":2", "\"cpus\":02"); })],
  ["R4 another runtime", host((h) => { h.Runtime = "runc"; })],
  ["R4c an image path that climbs", { method: "GET", path: "/v1.47/images/a/../../containers/json" }],
  // Version 2: the sandbox id names the sandbox, of the body's own kind, and takes no other variable's place.
  ["R4 a ua- body naming a ca- sandbox id", uaBody((b) => { b.Env[5] = `MINDSTONE_SANDBOX_ID=${CA}`; })],
  ["R4 a ca- body naming a ua- sandbox id", shape((b) => { b.Env[5] = `MINDSTONE_SANDBOX_ID=${UA}`; })],
  // A ca- prefix, so the kind rule passes it and only the id's form can refuse it.
  ["R4 a sandbox id of another form", shape((b) => { b.Env[5] = "MINDSTONE_SANDBOX_ID=ca-not-hex"; })],
  ["R4 the sandbox id in the credential's place", shape((b) => { b.Env[4] = `MINDSTONE_SANDBOX_EGRESS_CREDENTIAL=${CA}`; })],
  // Version 3: the project label, of its form, required, and none on a User agent's container.
  ["R4 a ua- sandbox with a project label other than none", uaBody((b) => { b.Labels["com.mindstone.sandbox.project"] = "native-linux:2049:131074"; })],
  ["R4 a project label of another form", shape((b) => { b.Labels["com.mindstone.sandbox.project"] = "/home/dev/game"; })],
  ["R4 a missing project label", shape((b) => { delete b.Labels["com.mindstone.sandbox.project"]; })],
  ["R4 limits label not canonical", shape((b) => { b.Labels["com.mindstone.sandbox.limits"] = JSON.stringify({ cpus: 1, memoryMb: 2048, pids: 256, workspaceMb: 1024, commandTimeoutSeconds: 300 }); })],
];
for (const [what, request] of C5) expectRefused("C5", `${what} is refused`, validateEngineRequest, request);

// --- C6: every key of the engine's container create request that the template doesn't use is refused, added alone. ---
const CONTAINER_CONFIG_KEYS = ["Hostname", "Domainname", "User", "AttachStdin", "AttachStdout", "AttachStderr", "ExposedPorts", "Tty", "OpenStdin", "StdinOnce", "Env", "Cmd", "Healthcheck", "ArgsEscaped", "Image", "Volumes", "WorkingDir", "Entrypoint", "NetworkDisabled", "MacAddress", "OnBuild", "Labels", "StopSignal", "StopTimeout", "Shell", "HostConfig", "NetworkingConfig"];
const HOST_CONFIG_KEYS = ["CpuShares", "Memory", "CgroupParent", "BlkioWeight", "BlkioWeightDevice", "BlkioDeviceReadBps", "BlkioDeviceWriteBps", "BlkioDeviceReadIOps", "BlkioDeviceWriteIOps", "CpuPeriod", "CpuQuota", "CpuRealtimePeriod", "CpuRealtimeRuntime", "CpusetCpus", "CpusetMems", "Devices", "DeviceCgroupRules", "DeviceRequests", "KernelMemoryTCP", "MemoryReservation", "MemorySwap", "MemorySwappiness", "NanoCpus", "OomKillDisable", "Init", "PidsLimit", "Ulimits", "CpuCount", "CpuPercent", "IOMaximumIOps", "IOMaximumBandwidth", "Binds", "ContainerIDFile", "LogConfig", "NetworkMode", "PortBindings", "RestartPolicy", "AutoRemove", "VolumeDriver", "VolumesFrom", "Mounts", "ConsoleSize", "Annotations", "CapAdd", "CapDrop", "CgroupnsMode", "Dns", "DnsOptions", "DnsSearch", "ExtraHosts", "GroupAdd", "IpcMode", "Cgroup", "Links", "OomScoreAdj", "PidMode", "Privileged", "PublishAllPorts", "ReadonlyRootfs", "SecurityOpt", "StorageOpt", "Tmpfs", "UTSMode", "UsernsMode", "ShmSize", "Sysctls", "Runtime", "Isolation", "MaskedPaths", "ReadonlyPaths"];
// Keys the template may carry: each is checked by its own rule, not by being absent.
const TEMPLATE_TOP = new Set(Object.keys(PA_BODY));
const TEMPLATE_HOST = new Set([...Object.keys(PA_BODY.HostConfig), "Runtime"]);
let addedKeys = 0;
for (const key of CONTAINER_CONFIG_KEYS.filter((k) => !TEMPLATE_TOP.has(k))) {
  addedKeys += 1;
  expectRefused("C6", `ContainerConfig.${key} added is refused`, validateEngineRequest, shape((b) => { b[key] = "x"; }));
}
for (const key of HOST_CONFIG_KEYS.filter((k) => !TEMPLATE_HOST.has(k))) {
  addedKeys += 1;
  expectRefused("C6", `HostConfig.${key} added is refused`, validateEngineRequest, host((h) => { h[key] = 0; }));
}
// The rows above refuse one dummy value per key. These check the declared key sets themselves, so a key the schema
// starts to declare with a type (CapAdd as a list, say) fails here even where its dummy value would still be refused.
const def = (n) => ENGINE_REQUESTS_SCHEMA.$defs[n];
const sameKeys = (a, b) => a.length === b.length && a.every((k) => b.includes(k));
const HOST_ALLOWED = ["Init", "ReadonlyRootfs", "Privileged", "CapDrop", "SecurityOpt", "IpcMode", "CgroupnsMode", "RestartPolicy", "NetworkMode", "Memory", "MemorySwap", "NanoCpus", "PidsLimit", "Runtime", "Tmpfs", "Mounts"];
const TOP_ALLOWED = ["Image", "User", "Hostname", "Env", "Labels", "HostConfig", "NetworkingConfig"];
if (def("hostConfig").additionalProperties === false && sameKeys(Object.keys(def("hostConfig").properties), HOST_ALLOWED)) ok("C6", "HostConfig declares only the template's keys");
else fail("C6", "HostConfig declares only the template's keys", Object.keys(def("hostConfig").properties).filter((k) => !HOST_ALLOWED.includes(k)).join(", "));
if (def("containerShape").additionalProperties === false && sameKeys(Object.keys(def("containerShape").properties), TOP_ALLOWED)) ok("C6", "the container body declares only the template's keys");
else fail("C6", "the container body declares only the template's keys", Object.keys(def("containerShape").properties).filter((k) => !TOP_ALLOWED.includes(k)).join(", "));
expectRefused("C6", "a key the engine API doesn't have yet is refused", validateEngineRequest, host((h) => { h.FutureKey = true; }));
if (addedKeys >= 60) ok("C6", `${addedKeys} keys outside the template were each tried`); else fail("C6", "enough keys outside the template were tried", String(addedKeys));

// --- C7: the guard's answers. ---
expectValid("C7", "an ok answer with a container id validates", validateGuardAnswer, { ok: true, containerId: EID });
expectValid("C7", "a list answer validates", validateGuardAnswer, {
  ok: true,
  containers: [{ engineId: EID, name: net(UA), state: "exited", labels: { "com.mindstone.sandbox": "1" } }],
  networks: [{ engineId: EID, name: net(UA), labels: {}, members: [EID] }],
  volumes: [{ name: "mindstone-sbx-orphan-test", labels: {} }],
});
// Version 2: egress's address and subnet (connect, list) and the pinned image (state).
expectValid("C7", "a connect answer with egress's address and subnet validates", validateGuardAnswer, { ok: true, egressAddress: "10.1.0.3", networkSubnet: "10.1.0.0/24" });
expectValid("C7", "a state answer with the image id validates", validateGuardAnswer, { ok: true, serving: true, imageId: `sha256:${"a".repeat(64)}` });
// Version 3: the project folder the host approved, as its identity, never its path.
expectValid("C7", "a state answer with the approved project's identity validates", validateGuardAnswer, { ok: true, serving: true, imageId: `sha256:${"a".repeat(64)}`, projectId: "native-linux:2049:131074" });
expectValid("C7", "a listed network with egress's address validates", validateGuardAnswer, { ok: true, networks: [{ engineId: "e".repeat(64), name: "mindstone-sbx-ua-x", labels: {}, members: [], egressAddress: "10.1.0.3", networkSubnet: "10.1.0.0/24" }] });
for (const [what, answer] of [
  ["an address with its prefix length", { ok: true, egressAddress: "10.1.0.3/24" }],
  ["an address past 255", { ok: true, egressAddress: "10.1.0.256" }],
  ["an IPv6 address", { ok: true, egressAddress: "fd00:10::3" }],
  ["a subnet past /32", { ok: true, networkSubnet: "10.1.0.0/33" }],
  ["a subnet with no length", { ok: true, networkSubnet: "10.1.0.0" }],
  ["an image id in upper case", { ok: true, imageId: `sha256:${"A".repeat(64)}` }],
  ["an image by name", { ok: true, imageId: "alpine:latest" }],
  ["a project id that is a path", { ok: true, projectId: "/home/dev/game" }],
  ["a project id of another engine class", { ok: true, projectId: "linux:2049:131074" }],
  ["a listed network's address with its prefix", { ok: true, networks: [{ engineId: "e".repeat(64), name: "mindstone-sbx-ua-x", labels: {}, members: [], egressAddress: "10.1.0.3/24" }] }],
]) expectRefused("C7", `${what} is refused`, validateGuardAnswer, answer);
expectValid("C7", "a refusal with a code validates", validateGuardAnswer, { ok: false, error: "engine_unsupported", detail: "the engine can't serve Docker API 1.47" });
expectValid("C7", "a start_not_allowed refusal validates (version 3)", validateGuardAnswer, { ok: false, error: "start_not_allowed" });
expectRefused("C7", "a refusal with an unknown code is refused", validateGuardAnswer, { ok: false, error: "oops" });
expectRefused("C7", "an answer carrying a token is refused", validateGuardAnswer, { ok: true, token: "x" });
expectRefused("C7", "a refusal that says ok is refused", validateGuardAnswer, { ok: true, error: "engine_error" });

// --- C8: the configured agents' id rule, the same in the function, the vector file and the design. ---
const vectors = JSON.parse(readFileSync(join(ROOT, "sandbox/control/ca-test-vector.json"), "utf8")).vectors;
const design = readFileSync(join(ROOT, "docs/refactor/MULTI_USER_AGENTS_DESIGN.md"), "utf8");
for (const { configuredId, sandboxId } of vectors) {
  const computed = configuredAgentSandboxId(configuredId);
  if (computed === sandboxId) ok("C8", `${configuredId} gives ${sandboxId}`); else fail("C8", `${configuredId} gives ${sandboxId}`, computed);
  if (design.includes(`\`${configuredId}\` gives \`${sandboxId}\``)) ok("C8", `the design states ${configuredId} gives ${sandboxId}`);
  else fail("C8", `the design states ${configuredId} gives ${sandboxId}`);
  expectValid("C8", `${sandboxId} is a valid sandbox id`, validateGuardCall, { call: "start", id: sandboxId });
}
if (vectors.length >= 2) ok("C8", "the vector file has at least two vectors"); else fail("C8", "the vector file has at least two vectors");

// --- C9: the validator itself, on rules the schemas above rely on. ---
expectRefused("C9", "a value matching two oneOf branches is refused", compile({ oneOf: [{ type: "object" }, { type: "object" }] }), {});
expectValid("C9", "a value matching one oneOf branch validates", compile({ oneOf: [{ type: "object" }, { type: "array" }] }), {});
expectRefused("C9", "an object with a key the const doesn't have is refused", compile({ const: { Name: "no" } }), { Name: "no", MaximumRetryCount: 3 });
expectRefused("C9", "an object missing a key the const has is refused", compile({ const: { Name: "no" } }), {});
expectRefused("C9", "an array longer than the const is refused", compile({ const: ["ALL"] }), ["ALL", "NET_RAW"]);
expectRefused("C9", "1.5 is not an integer", compile({ type: "integer" }), 1.5);
expectValid("C9", "2 is an integer", compile({ type: "integer" }), 2);
expectRefused("C9", "true is not the string true", compile({ const: "true" }), true);
expectValid("C9", "maxLength counts code points, not UTF-16 units", compile({ type: "string", maxLength: 2 }), "\u00e9\u{1F600}");
expectRefused("C9", "a missing required key is refused", compile({ type: "object", required: ["id"] }), {});
expectRefused("C9", "a pattern is matched with its anchors, not as a substring", compile({ type: "string", pattern: "^a$" }), "ba");
expectRefused("C9", "maxItems is checked", compile({ type: "array", maxItems: 1 }), [1, 2]);
expectRefused("C9", "minItems is checked", compile({ type: "array", minItems: 2 }), [1]);
expectRefused("C9", "minProperties is checked", compile({ type: "object", minProperties: 1 }), {});
expectRefused("C9", "maxProperties is checked", compile({ type: "object", maxProperties: 1 }), { a: 1, b: 2 });
expectRefused("C9", "maxLength is checked", compile({ type: "string", maxLength: 3 }), "abcd");
expectRefused("C9", "minLength is checked", compile({ type: "string", minLength: 2 }), "a");
expectRefused("C9", "enum is checked", compile({ enum: ["a", "b"] }), "c");
expectRefused("C9", "minimum is checked", compile({ type: "integer", minimum: 2 }), 1);
expectRefused("C9", "maximum is checked", compile({ type: "integer", maximum: 2 }), 3);
expectRefused("C9", "every allOf branch is checked", compile({ allOf: [{ type: "object" }, { required: ["a"] }] }), {});
expectRefused("C9", "items is checked for every element", compile({ type: "array", items: { type: "string" } }), ["a", 1]);
expectRefused("C9", "an additionalProperties schema is checked", compile({ type: "object", additionalProperties: { type: "string" } }), { a: 1 });
expectValid("C9", "an additionalProperties schema passes a good value", compile({ type: "object", additionalProperties: { type: "string" } }), { a: "x" });
expectRefused("C9", "propertyNames is checked", compile({ type: "object", propertyNames: { pattern: "^a$" } }), { b: 1 });
expectRefused("C9", "a false property schema refuses the key", compile({ type: "object", properties: { a: false } }), { a: 1 });
expectRefused("C9", "a $ref is followed", compile({ $ref: "#/$defs/s", $defs: { s: { type: "string" } } }), 1);

console.log(`${rows} rows, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("PASS: the sandbox contract refuses every guard call and engine request outside its schemas (#396)");
