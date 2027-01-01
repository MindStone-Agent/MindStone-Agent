#!/usr/bin/env bash
set -euo pipefail

# Sandboxed shell (#218). Needs Docker with Compose. Runs the sandbox from deploy/docker/compose.yml
# (its real definition: read-only root, no capabilities, no new privileges, limits, internal network),
# a native gateway with sandbox.enabled, and a stub model that calls the tools. The sandbox is reached
# through a small relay on the compose project's internal network, as the gateway reaches it in the
# stack; the relay only forwards to the sandbox.
#
# The proof:
#   bash `hostname` answers the sandbox's name; reading the gateway's auth file fails; the command's
#   environment holds nothing of the gateway's; curl to the internet fails; write, read and edit
#   change files in the sandbox and nothing on the gateway; a stopped turn kills its `sleep 600`.
#   A setsid process ends with its command, and a `docker exec` process started before or during a command outlives it (#659).
#   The sandbox logs "reaping on (a child of docker-init, which is PID 1)": the server reaps only inside its own
#   container (#848), and the stack's `init: true` makes it docker-init's child. A sandbox container run any other way
#   should use --init as well; scripts/smoke-sandbox-reaper-image.sh covers the image without and with it.
# Fail closed: an unreachable sandbox, a wrong token and a missing token each run nothing anywhere.
# Also: the compose definition and the running container carry the hardening; no service in compose.yml
# (the shared-sandbox stack) mounts the Docker socket, and with compose.agent-sandboxes.yml (per-agent
# mode, #396) only sandbox-guard does; the image is pinned by digest; non-owner turns get no built-ins
# in sandbox mode, and a regular user's live turn gets no tools at all (the memory tools are owner-only); the
# guard refuses a session whose built-in names aren't exactly the sandbox's tools.
# Skills with files (#403): the sandbox mounts the gateway's skill-files volume read-only at /skills
# (bound here to a host folder the native gateway fills, MINDSTONE_SKILL_FILES_DIR). A skill installed
# from the CLI and from the admin API is readable there, skill_load points at it, nothing in /skills can
# be written (uid 1000 or root), scripts run through an interpreter but not directly, and an uninstall
# takes the files away.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-sandbox-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 52))"
RELAY_PORT="$((SMOKE_PORT_BASE + 55))"
PROJECT="msbxsmoke$$"
COMPOSE_DIR="${TEMP_RUNTIME}/compose"
# The skill-files volume, bound to a host folder the native gateway writes (#403). Not under TMPDIR: Docker
# Desktop shares the home folder with its VM by default, but not always the temporary folder, and a bind of
# a folder it doesn't share silently mounts an empty one. MINDSTONE_SMOKE_BIND_DIR picks another parent.
SKILL_FILES_PARENT="$(mktemp -d "${MINDSTONE_SMOKE_BIND_DIR:-${HOME}}/.mindstone-sandbox-smoke.XXXXXX")"
SKILL_FILES_HOST="$(cd "${SKILL_FILES_PARENT}" && pwd -P)/skill-files"
STUB_PID=""
GATEWAY_PID=""

if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose); elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose); else echo "FAIL: Docker Compose is needed" >&2; exit 1; fi
dc() { (cd "${COMPOSE_DIR}" && MINDSTONE_SANDBOX_WORKSPACE_SIZE=64m MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" RELAY_PORT="${RELAY_PORT}" SKILL_FILES_HOST="${SKILL_FILES_HOST}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml -f smoke.yml "$@"); }

cleanup() {
  [[ -n "${GATEWAY_PID}" ]] && kill "${GATEWAY_PID}" 2>/dev/null || true
  [[ -n "${STUB_PID}" ]] && kill "${STUB_PID}" 2>/dev/null || true
  dc down -v --remove-orphans >/dev/null 2>&1 || true
  [[ -n "${KEEP_SMOKE_RUNTIME:-}" ]] || rm -rf "${TEMP_RUNTIME}" "${SKILL_FILES_PARENT}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- gateway log tail ---" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Sandboxed shell smoke test =="
echo "compose project ${PROJECT}: it builds the image ${PROJECT}-sandbox, labeled mindstone.smoke.run=${PROJECT}"
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- The compose definition ---------------------------------------------------
mkdir -p "${COMPOSE_DIR}"
cp deploy/docker/compose.yml "${COMPOSE_DIR}/compose.yml"
: >"${COMPOSE_DIR}/gateway.env"; : >"${COMPOSE_DIR}/console.env"; : >"${COMPOSE_DIR}/search.env"; : >"${COMPOSE_DIR}/librechat.yaml"
RELAY_IMAGE="$(sed -n 's/^FROM \([^ ]*\).*/\1/p' sandbox/Dockerfile | head -1)"
cat >"${COMPOSE_DIR}/smoke.yml" <<YAML
services:
  relay:
    image: ${RELAY_IMAGE}
    command: ["node", "-e", "const net = require('net'); net.createServer((c) => { const u = net.connect(8080, 'sandbox'); c.pipe(u); u.pipe(c); c.on('close', () => u.destroy()); u.on('close', () => c.destroy()); c.on('error', () => u.destroy()); u.on('error', () => c.destroy()); }).listen(8080, '0.0.0.0');"]
    networks: [sandbox, relay]
    ports: ["127.0.0.1:\${RELAY_PORT}:8080"]
  # The skill-files volume as a host folder the native gateway fills (#403): a bind with the same target, so it
  # takes the volume's place, read-only as the stack mounts it. (A local volume bound to a host path doesn't
  # work on Docker Desktop, whose daemon can't see the host's paths.)
  # The image this smoke builds (${PROJECT}-sandbox) carries the run's label, so whoever cleans up after it can check
  # an image is this run's before removing it.
  sandbox:
    build:
      labels:
        mindstone.smoke.run: "${PROJECT}"
    volumes:
      - type: bind
        source: "\${SKILL_FILES_HOST}"
        target: /skills
        read_only: true
networks:
  relay: {}
YAML
mkdir -p "${SKILL_FILES_HOST}"
# The stack's own definition, without the smoke's override (which binds /skills to a host folder).
(cd "${COMPOSE_DIR}" && MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml config --format json) >"${TEMP_RUNTIME}/compose.json" || fail "docker compose config"
node - "${TEMP_RUNTIME}/compose.json" sandbox/Dockerfile <<'NODE' || fail "the compose definition"
const fs = require("fs");
const c = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const bad = [];
const s = c.services.sandbox;
if (!s) bad.push("no sandbox service");
else {
  if (s.read_only !== true) bad.push("sandbox root is not read-only");
  if (JSON.stringify(s.cap_drop) !== '["ALL"]') bad.push("sandbox does not drop every capability: " + JSON.stringify(s.cap_drop));
  if (s.cap_add?.length) bad.push("sandbox adds capabilities: " + JSON.stringify(s.cap_add));
  if (!(s.security_opt ?? []).includes("no-new-privileges:true")) bad.push("sandbox allows new privileges");
  if (s.user !== "1000:1000") bad.push("sandbox user is not 1000:1000: " + s.user);
  if (s.privileged) bad.push("sandbox is privileged");
  if (!(s.pids_limit > 0)) bad.push("sandbox has no process limit");
  if (!(Number(s.mem_limit) > 0)) bad.push("sandbox has no memory limit");
  if (!(s.cpus > 0)) bad.push("sandbox has no CPU limit");
  if (JSON.stringify(Object.keys(s.networks ?? {})) !== '["sandbox"]') bad.push("sandbox is on networks other than its own: " + JSON.stringify(Object.keys(s.networks ?? {})));
  if (s.ports?.length) bad.push("sandbox publishes ports");
  if (s.environment && Object.keys(s.environment).some((k) => /TOKEN|KEY|SECRET|PASSWORD/i.test(k) && k !== "SANDBOX_TOKEN_FILE")) bad.push("sandbox gets a secret in its environment");
  if (s.env_file?.length) bad.push("sandbox reads an env file");
  const vols = (s.volumes ?? []).map((v) => `${v.source}:${v.target}:${v.read_only === true}`);
  if (JSON.stringify(vols) !== JSON.stringify(["sandbox-token:/run/mindstone-sandbox:true", "skill-files:/skills:true"])) bad.push("sandbox mounts something else, or something writable: " + JSON.stringify(vols));
  // Writable only in memory, with a fixed size: a command can't fill the disk the stack writes to.
  const tmpfs = s.tmpfs ?? [];
  if (!tmpfs.some((t) => /^\/workspace:size=\d+[kmg]?,/.test(t))) bad.push("/workspace is not a sized in-memory folder: " + JSON.stringify(tmpfs));
  if (!tmpfs.some((t) => /^\/tmp:size=/.test(t))) bad.push("/tmp is not a sized in-memory folder");
  if (s.build?.dockerfile !== "sandbox/Dockerfile") bad.push("sandbox is not built from sandbox/Dockerfile");
}
if (c.networks?.sandbox?.internal !== true) bad.push("the sandbox network is not internal");
// Skills' files (#403): the gateway writes the volume, the sandbox reads it, nothing else mounts it.
const gw = c.services.gateway ?? {};
const gwSkill = (gw.volumes ?? []).filter((v) => v.source === "skill-files");
if (gwSkill.length !== 1 || gwSkill[0].target !== "/home/node/.mindstone-skill-files" || gwSkill[0].read_only === true) bad.push("the gateway does not write the skill-files volume at /home/node/.mindstone-skill-files: " + JSON.stringify(gwSkill));
if (gw.environment?.MINDSTONE_SKILL_FILES_DIR !== "/home/node/.mindstone-skill-files") bad.push("the gateway is not told where to write skills' files: " + JSON.stringify(gw.environment?.MINDSTONE_SKILL_FILES_DIR));
for (const [name, svc] of Object.entries(c.services)) {
  if (name === "gateway" || name === "sandbox") continue;
  if ((svc.volumes ?? []).some((v) => v.source === "skill-files")) bad.push(`${name} mounts the skill-files volume`);
}
if (!Object.keys(c.services.gateway?.networks ?? {}).includes("sandbox")) bad.push("the gateway is not on the sandbox network");
// What reaches the engine, by containment, not path text (the same rule as smoke-agent-sandbox-compose.mjs, S2-2): a
// host path reaches it when it equals, contains or is inside one of the engine's paths (and `/` contains them all), so
// /var/run, /run and a volume bound to /run count, not only a path that spells docker.sock. A mount's host paths: a
// bind's source, and a volume's device when the volume is a local bind (driver_opts o=bind).
const ENGINE = ["/var/run/docker.sock", "/run/docker.sock", "/var/lib/docker", "/run/docker", "/var/run/docker", "/run/containerd", "/var/run/containerd", "/var/lib/containerd"];
const norm = (p) => require("path").posix.normalize(String(p)).replace(/(.)\/+$/, "$1");
const within = (outer, inner) => outer === "/" || inner === outer || inner.startsWith(`${outer}/`);
const reaches = (p, extra = []) => typeof p === "string" && p.startsWith("/") && (norm(p) === "/" || /(^|\/)\.local\/share\/docker(\/|$)/.test(norm(p)) || [...ENGINE, ...extra].map(norm).some((e) => within(norm(p), e) || within(e, norm(p))));
const bindDevice = (v) => (String(v?.driver_opts?.o ?? "").split(",").some((o) => ["bind", "rbind"].includes(o.trim())) ? v.driver_opts.device : undefined);
const hostPaths = (cfg, v) => (v?.type === "bind" ? [v.source] : v?.type === "volume" ? [bindDevice(cfg.volumes?.[v.source])] : []).filter((p) => typeof p === "string");
for (const [name, svc] of Object.entries(c.services)) {
  for (const v of svc.volumes ?? []) if (hostPaths(c, v).some((p) => reaches(p))) bad.push(`${name} mounts the Docker socket in compose.yml (the shared-sandbox stack): ${v.source}:${v.target}`);
}
for (const [key, v] of Object.entries(c.volumes ?? {})) if (reaches(bindDevice(v))) bad.push(`volume ${key} binds ${v.driver_opts.device}, which reaches the engine`);
const dockerfile = fs.readFileSync(process.argv[3], "utf8");
if (!/^FROM \S+@sha256:[0-9a-f]{64}\s*$/m.test(dockerfile)) bad.push("sandbox/Dockerfile's base image is not pinned by digest");
if (!/^USER 1000:1000$/m.test(dockerfile)) bad.push("sandbox/Dockerfile does not end as uid 1000");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: compose: the sandbox is read-only, unprivileged, limited, alone on an internal network, mounts only its token and skills' files (both read-only); only the gateway writes skills' files; no service in compose.yml (the shared-sandbox stack) mounts the Docker socket; the image is pinned");
NODE

# Per-agent mode (#396): compose.agent-sandboxes.yml adds the engine guard, the one service that mounts the Docker
# socket, on purpose. The row above stays for compose.yml alone; with the overlay (every profile on, so every service
# is checked), sandbox-guard mounts it and nothing else does: the same containment test (the guard's own socket source
# counts as the engine's too), and the list must be exactly the guard, so a second holder or a guard without it fails.
# scripts/smoke-agent-sandbox-compose.sh checks the rest (G1 to G13).
cp deploy/docker/compose.agent-sandboxes.yml "${COMPOSE_DIR}/compose.agent-sandboxes.yml"
AGENT_ENV=(MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" MINDSTONE_INSTALL_ID=0123456789abcdef0123456789abcdef
  MINDSTONE_SANDBOX_IMAGE=mindstone-smoke-sandbox:fixture MINDSTONE_DOCKER_SOCKET_GID=991 MINDSTONE_GUARD_SOCKET_GID=10403)
AGENT_PROFILES="$(cd "${COMPOSE_DIR}" && env "${AGENT_ENV[@]}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml -f compose.agent-sandboxes.yml config --profiles | paste -sd, -)" || fail "docker compose config --profiles with compose.agent-sandboxes.yml"
(cd "${COMPOSE_DIR}" && env "${AGENT_ENV[@]}" COMPOSE_PROFILES="${AGENT_PROFILES}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml -f compose.agent-sandboxes.yml config --format json) >"${TEMP_RUNTIME}/compose-agent-sandboxes.json" || fail "docker compose config with compose.agent-sandboxes.yml"
node - "${TEMP_RUNTIME}/compose-agent-sandboxes.json" <<'NODE' || fail "the Docker socket with compose.agent-sandboxes.yml"
const c = JSON.parse(require("fs").readFileSync(process.argv[2], "utf8"));
// What reaches the engine, by containment, not path text (the same rule as smoke-agent-sandbox-compose.mjs, S2-2): a
// host path reaches it when it equals, contains or is inside one of the engine's paths (and `/` contains them all), so
// /var/run, /run and a volume bound to /run count, not only a path that spells docker.sock. A mount's host paths: a
// bind's source, and a volume's device when the volume is a local bind (driver_opts o=bind).
const ENGINE = ["/var/run/docker.sock", "/run/docker.sock", "/var/lib/docker", "/run/docker", "/var/run/docker", "/run/containerd", "/var/run/containerd", "/var/lib/containerd"];
const norm = (p) => require("path").posix.normalize(String(p)).replace(/(.)\/+$/, "$1");
const within = (outer, inner) => outer === "/" || inner === outer || inner.startsWith(`${outer}/`);
const reaches = (p, extra = []) => typeof p === "string" && p.startsWith("/") && (norm(p) === "/" || /(^|\/)\.local\/share\/docker(\/|$)/.test(norm(p)) || [...ENGINE, ...extra].map(norm).some((e) => within(norm(p), e) || within(e, norm(p))));
const bindDevice = (v) => (String(v?.driver_opts?.o ?? "").split(",").some((o) => ["bind", "rbind"].includes(o.trim())) ? v.driver_opts.device : undefined);
const hostPaths = (cfg, v) => (v?.type === "bind" ? [v.source] : v?.type === "volume" ? [bindDevice(cfg.volumes?.[v.source])] : []).filter((p) => typeof p === "string");
const guardSource = (c.services["sandbox-guard"]?.volumes ?? []).find((v) => v.type === "bind" && v.target === "/var/run/docker.sock")?.source;
const extra = typeof guardSource === "string" ? [guardSource] : [];
const holders = Object.entries(c.services).filter(([, svc]) => (svc.volumes ?? []).some((v) => hostPaths(c, v).some((p) => reaches(p, extra)))).map(([name]) => name).sort();
if (JSON.stringify(holders) !== '["sandbox-guard"]') { console.error("the services that mount the Docker socket with compose.agent-sandboxes.yml: " + JSON.stringify(holders)); process.exit(1); }
console.log("ok: compose.yml with compose.agent-sandboxes.yml (per-agent mode): only sandbox-guard mounts the Docker socket");
NODE

# --- Start the sandbox (with its token) and the relay ---------------------------
SANDBOX_TOKEN="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
TOKEN_FILE="${TEMP_RUNTIME}/sandbox-token"
printf '%s\n' "${SANDBOX_TOKEN}" >"${TOKEN_FILE}"; chmod 600 "${TOKEN_FILE}"
dc build sandbox >"${TEMP_RUNTIME}/build.log" 2>&1 || { tail -20 "${TEMP_RUNTIME}/build.log" >&2; fail "building the sandbox image"; }
docker volume create "${PROJECT}_sandbox-token" >/dev/null
printf '%s\n' "${SANDBOX_TOKEN}" | docker run --rm -i --user 1000:1000 -v "${PROJECT}_sandbox-token:/run/mindstone-sandbox" --entrypoint sh "${PROJECT}-sandbox" -c 'cat > /run/mindstone-sandbox/token && chmod 600 /run/mindstone-sandbox/token' || fail "writing the sandbox token"
dc up -d sandbox relay >"${TEMP_RUNTIME}/up.log" 2>&1 || { cat "${TEMP_RUNTIME}/up.log" >&2; fail "starting the sandbox"; }
SANDBOX_ID="$(dc ps -q sandbox)"
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${RELAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${RELAY_PORT}/health" >/dev/null || fail "the sandbox did not answer through the relay"
docker inspect "${SANDBOX_ID}" >"${TEMP_RUNTIME}/inspect.json"
node - "${TEMP_RUNTIME}/inspect.json" "${PROJECT}" <<'NODE' || fail "the running sandbox"
const [i] = JSON.parse(require("fs").readFileSync(process.argv[2], "utf8"));
const h = i.HostConfig, bad = [];
if (h.ReadonlyRootfs !== true) bad.push("root is writable");
if (JSON.stringify(h.CapDrop) !== '["ALL"]') bad.push("capabilities: " + JSON.stringify(h.CapDrop));
if (!(h.SecurityOpt ?? []).includes("no-new-privileges:true")) bad.push("new privileges allowed");
if (h.Privileged) bad.push("privileged");
if (!(h.PidsLimit > 0) || !(h.Memory > 0) || !(h.NanoCpus > 0)) bad.push("limits missing: " + JSON.stringify({ pids: h.PidsLimit, mem: h.Memory, cpus: h.NanoCpus }));
if (i.Config.User !== "1000:1000") bad.push("user " + i.Config.User);
const nets = Object.keys(i.NetworkSettings.Networks);
if (JSON.stringify(nets) !== JSON.stringify([`${process.argv[3]}_sandbox`])) bad.push("networks " + JSON.stringify(nets));
// By containment (as the compose rows above), over binds: a volume's Source is the engine's own folder for it
// (/var/lib/docker/volumes/...) whatever the volume holds; a volume bound to a host path is the compose rows' to catch.
const ENGINE = ["/var/run/docker.sock", "/run/docker.sock", "/var/lib/docker", "/run/docker", "/var/run/docker", "/run/containerd", "/var/run/containerd", "/var/lib/containerd"];
const norm = (p) => require("path").posix.normalize(String(p)).replace(/(.)\/+$/, "$1");
const within = (outer, inner) => outer === "/" || inner === outer || inner.startsWith(`${outer}/`);
const reaches = (p) => typeof p === "string" && p.startsWith("/") && ENGINE.map(norm).some((e) => within(norm(p), e) || within(e, norm(p)));
const reaching = (i.Mounts ?? []).filter((m) => m.Type === "bind" && reaches(m.Source));
if (reaching.length) bad.push("the shared sandbox mounts the Docker socket: " + JSON.stringify(reaching.map((m) => m.Source)));
const skillsMount = (i.Mounts ?? []).filter((m) => m.Destination === "/skills");
if (skillsMount.length !== 1 || skillsMount[0].RW !== false) bad.push("/skills is not mounted read-only: " + JSON.stringify(skillsMount));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: the running sandbox: read-only root, no capabilities, no new privileges, limits, uid 1000, only its internal network, /skills read-only");
NODE

# --- The stub model and the gateway --------------------------------------------
# A user message ending in TOOL:<name>:<json> gets that tool call; the request after a tool result
# gets "TOOL-DONE". Every request is logged, so the tool results can be read back.
STUB_LOG="${TEMP_RUNTIME}/stub.jsonl"
node - >"${TEMP_RUNTIME}/stub.json" <<'NODE' &
const fs = require("fs");
const log = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/stub.jsonl";
const server = require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => { raw += c; });
  req.on("end", () => {
    if (req.method === "GET") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ object: "list", data: [{ id: "m1", object: "model" }] })); return; }
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const messages = Array.isArray(body.messages) ? body.messages : [];
    fs.appendFileSync(log, JSON.stringify({ messages, tools: (body.tools ?? []).map((t) => t.function?.name) }) + "\n");
    const last = messages.at(-1) ?? {};
    const text = typeof last.content === "string" ? last.content : (Array.isArray(last.content) ? last.content.map((p) => p.text ?? "").join("") : "");
    const call = last.role === "tool" ? undefined : /TOOL:(\w+):(\{.*\})\s*$/s.exec(text);
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "" }, null));
    if (call) {
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_" + Date.now(), type: "function", function: { name: call[1], arguments: call[2] } }] }, null));
      res.write(chunk({}, "tool_calls"));
    } else {
      res.write(chunk({ content: "TOOL-DONE" }, null));
      res.write(chunk({}, "stop"));
    }
    res.end("data: [DONE]\n\n");
  });
});
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
NODE
STUB_PID=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub: " + r.error); process.exit(1); }'
# The gateway's own secrets the sandbox must not reach.
AUTH_FILE="${TEMP_RUNTIME}/pi-agent/auth.json"
[[ -f "${AUTH_FILE}" ]] || printf '{"stub":{"type":"api_key","key":"GATEWAY-AUTH-SECRET-7731"}}\n' >"${AUTH_FILE}"
WORK="${TEMP_RUNTIME}/gateway-work"
mkdir -p "${WORK}"

# $1 = sandbox JSON, $2 = routing.pi JSON (merged)
set_config() {
  SANDBOX_JSON="$1" PI_JSON="${2:-}" WORK="${WORK}" node <<'NODE'
const fs = require("fs");
const p = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "none" } };
c.gateway.http = { ...(c.gateway.http ?? {}), chatCompletions: { enabled: true } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", pi: { agentDir: `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`, ...JSON.parse(process.env.PI_JSON || "{}") } };
c.session = { mode: "single", defaultSessionKey: "agent:default:main" };
c.workspace = { root: process.env.WORK };
c.sandbox = JSON.parse(process.env.SANDBOX_JSON);
fs.mkdirSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/agents/default`, { recursive: true });
fs.writeFileSync(p, JSON.stringify(c, null, 2) + "\n");
NODE
}
# Where the sandbox is and its token come from the gateway's environment only. A config naming
# another URL and token file is ignored (it could send any gateway file to any address).
SANDBOX_ON='{"enabled":true,"url":"http://127.0.0.1:9","tokenFile":"/etc/hosts"}'
set_config "${SANDBOX_ON}"

# start_gateway TOKEN_FILE [URL]
start_gateway() {
  [[ -n "${GATEWAY_PID}" ]] && { kill "${GATEWAY_PID}" 2>/dev/null || true; wait "${GATEWAY_PID}" 2>/dev/null || true; }
  MINDSTONE_SKILL_FILES_DIR="${SKILL_FILES_HOST}" MINDSTONE_SANDBOX_TOKEN_FILE="$1" MINDSTONE_SANDBOX_URL="${2:-http://127.0.0.1:${RELAY_PORT}}" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  GATEWAY_PID=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"
}
start_gateway "${TOKEN_FILE}"

# turn CONVERSATION TEXT [max seconds]: an owner's chat-completions turn; prints the HTTP status.
# SMOKE_ROLE=user (and SMOKE_USER_ID) makes it a regular Console user's turn instead.
turn() {
  local body
  body="$(CONTENT="$2" node -e 'console.log(JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: process.env.CONTENT }] }))')"
  curl -s -m "${3:-60}" -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' "http://127.0.0.1:${GATEWAY_PORT}/v1/chat/completions" \
    -H 'content-type: application/json' -H "x-mindstone-user-id: ${SMOKE_USER_ID:-smoke-admin}" -H "x-mindstone-user-role: ${SMOKE_ROLE:-admin}" \
    -H "x-mindstone-conversation-id: $1" -d "${body}" || true
}
# The last tool result the model was sent.
tool_result() {
  node -e '
    const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    for (let i = lines.length - 1; i >= 0; i--) {
      const m = lines[i].messages.filter((x) => x.role === "tool").at(-1);
      if (m) { process.stdout.write(typeof m.content === "string" ? m.content : JSON.stringify(m.content)); process.exit(0); }
    }
    process.exit(1);
  ' "${STUB_LOG}"
}
# The tools offered in the last request.
last_tools() { node -e 'const l = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n"); console.log(JSON.stringify(JSON.parse(l.at(-1)).tools.sort()))' "${STUB_LOG}"; }
expect_in() { [[ "$2" == *"$1"* ]] || fail "$3: expected to find '$1' in: ${2:0:600}"; }
expect_out() { [[ "$2" != *"$1"* ]] || fail "$3: must not contain '$1': ${2:0:600}"; }
# As root, so the server's cleanup of stray uid-1000 processes can't kill the check itself. Root
# here has no capabilities either: it can't read a 600 file of uid 1000's (use -u 1000 for those).
sandbox_exec() { docker exec -u 0 "${SANDBOX_ID}" sh -c "$1"; }

# --- The proof --------------------------------------------------------------------
[[ "$(turn hostname 'TOOL:bash:{"command":"hostname"}')" == 200 ]] || fail "the hostname turn"
# The owner's turn: the sandbox's four tools and share_file, and the memory tools every owner turn on the
# pi-session route has had since #120 (#320, 960dbf2); they run on the gateway, not in the sandbox or a shell.
# Also the agent's save tools (#349), todo (#342 item 3) and web_fetch (#342), gateway tools on owner turns by default.
[[ "$(last_tools)" == '["bash","edit","memory_feedback","memory_save","mindstone_memory_read","mindstone_memory_search","read","share_file","skill_describe","skill_load","todo","web_fetch","working_note_add","write"]' ]] || fail "the owner should be offered exactly bash, edit, memory_feedback (#188), memory_save, mindstone_memory_read, mindstone_memory_search, read, share_file, skill_describe (#462, the other built-ins off), skill_load (#342 item 5, the default qa skill), todo, web_fetch, working_note_add, write: $(last_tools)"
R="$(tool_result)"
expect_in "mindstone-sandbox" "${R}" "bash hostname"
expect_out "$(hostname)" "${R}" "bash hostname (the gateway's host name)"
echo "ok: bash hostname answers the sandbox's name"

# A regular Console user's turn in sandbox mode: no sandbox tools, no share_file, and no memory tools
# (those are the owner's only, #120). No delegate is configured yet, so there is nothing else to offer.
[[ "$(SMOKE_ROLE=user SMOKE_USER_ID=smoke-user turn user-turn 'USER-TURN-MARK hello')" == 200 ]] || fail "a regular user's turn: $(cat "${TEMP_RUNTIME}/reply.json")"
USER_TOOLS="$(node -e '
  const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const text = (m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content);
  const mine = rows.filter((r) => r.messages.some((m) => m.role === "user" && text(m).includes("USER-TURN-MARK")));
  if (mine.length !== 1) { console.log("control: " + mine.length + " requests carried the user turn"); process.exit(0); }
  console.log(JSON.stringify(mine[0].tools.sort()));
' "${STUB_LOG}")"
[[ "${USER_TOOLS}" == '[]' ]] || fail "a regular user's turn in sandbox mode should be offered no tools: ${USER_TOOLS}"
echo "ok: the owner's turn has the sandbox's tools, share_file and the memory tools; a regular user's has none"

[[ "$(turn authfile "TOOL:bash:{\"command\":\"cat ${AUTH_FILE}; echo EXIT=\$?\"}")" == 200 ]] || fail "the auth-file turn"
R="$(tool_result)"
expect_in "No such file" "${R}" "reading the gateway's auth file"
expect_out "GATEWAY-AUTH-SECRET" "${R}" "reading the gateway's auth file"
echo "ok: reading the gateway's auth file fails"

[[ "$(turn env 'TOOL:bash:{"command":"env; id"}')" == 200 ]] || fail "the env turn"
R="$(tool_result)"
expect_out "MINDSTONE" "${R}" "the command environment"
expect_out "${SANDBOX_TOKEN}" "${R}" "the command environment"
expect_out "PI_" "${R}" "the command environment"
expect_in "uid=1000" "${R}" "the command user"
echo "ok: the command's environment holds nothing of the gateway's, and it runs as uid 1000"

[[ "$(turn net 'TOOL:bash:{"command":"curl -sS -m 6 https://example.com; echo EXIT=$?; curl -sS -m 6 http://1.1.1.1; echo EXIT=$?; curl -sS -m 6 http://host.docker.internal:11434; echo EXIT=$?; getent hosts example.com; echo EXIT=$?"}' 90)" == 200 ]] || fail "the network turn"
R="$(tool_result)"
expect_out "Example Domain" "${R}" "curl to the internet"
expect_out "EXIT=0" "${R}" "curl to the internet, or a DNS lookup"
[[ "$(grep -o 'EXIT=' <<<"${R}" | wc -l | tr -d ' ')" == 4 ]] || fail "the network commands did not all run: ${R:0:600}"
echo "ok: curl to the internet, to a raw IP and to the host fails, and so does an outside DNS lookup"

[[ "$(turn files 'TOOL:write:{"path":"notes/a.txt","content":"SANDBOX-WRITE-MARK\n"}')" == 200 ]] || fail "the write turn"
FOUND="$(sandbox_exec 'grep -rl SANDBOX-WRITE-MARK /workspace --include=a.txt 2>/dev/null || true')"
[[ "${FOUND}" == /workspace/*files*/notes/a.txt ]] || fail "write should land in the conversation's folder in the sandbox, found: '${FOUND}'"
[[ -z "$(grep -rl SANDBOX-WRITE-MARK "${WORK}" "${PROJECT_ROOT}/notes" 2>/dev/null || true)" ]] || fail "write left a file on the gateway"
[[ "$(turn files 'TOOL:read:{"path":"notes/a.txt"}')" == 200 ]] || fail "the read turn"
expect_in "SANDBOX-WRITE-MARK" "$(tool_result)" "read"
[[ "$(turn files 'TOOL:edit:{"path":"notes/a.txt","edits":[{"oldText":"WRITE-MARK","newText":"EDITED-MARK"}]}')" == 200 ]] || fail "the edit turn"
[[ "$(sandbox_exec "cat '${FOUND}'")" == "SANDBOX-EDITED-MARK" ]] || fail "edit should change the file in the sandbox: $(sandbox_exec "cat '${FOUND}'")"
echo "ok: write, read and edit work on the sandbox's files, in the conversation's own folder, and leave nothing on the gateway"

# --- Skills with files (#403) ---------------------------------------------------------
# D3: a skill built from a folder with the CLI on the host and installed; the gateway publishes it within a tick.
SKILL_SRC="${TEMP_RUNTIME}/dock-skill-src"
mkdir -p "${SKILL_SRC}/files/references" "${SKILL_SRC}/files/scripts"
printf '# Dock skill\nRead references/x.md, then run scripts/hello.py.\n' >"${SKILL_SRC}/SKILL.md"
printf '{"id":"dock-cli","label":"Dock skill","description":"A skill with files, for the sandbox smoke"}\n' >"${SKILL_SRC}/skill.json"
printf 'SKILL-FILE-MARK\n' >"${SKILL_SRC}/files/references/x.md"
printf 'print("SKILL-SCRIPT-MARK")\n' >"${SKILL_SRC}/files/scripts/hello.py"
printf '#!/bin/sh\necho DIRECT-RAN\n' >"${SKILL_SRC}/files/scripts/hello.sh"
./scripts/mindstone skill build --from-dir "${SKILL_SRC}" >/dev/null || fail "building the skill from its folder"
./scripts/mindstone skill install dock-cli >/dev/null || fail "installing the skill"
for _ in $(seq 1 20); do [[ -f "${SKILL_FILES_HOST}/dock-cli/references/x.md" ]] && break; sleep 0.5; done
[[ -f "${SKILL_FILES_HOST}/dock-cli/references/x.md" ]] || fail "the gateway did not publish the CLI-installed skill within 10 s: $(ls -la "${SKILL_FILES_HOST}" 2>&1)"
[[ "$(turn skills 'TOOL:bash:{"command":"cat /skills/dock-cli/references/x.md; ls -la /skills/dock-cli"}')" == 200 ]] || fail "the skill-files bash turn"
expect_in "SKILL-FILE-MARK" "$(tool_result)" "reading a skill's file in the sandbox"
[[ "$(turn skills 'TOOL:read:{"path":"/skills/dock-cli/SKILL.md"}')" == 200 ]] || fail "the skill-files read turn"
expect_in "Read references/x.md" "$(tool_result)" "reading the skill's SKILL.md in the sandbox"
[[ "$(turn skills 'TOOL:skill_load:{"id":"dock-cli"}')" == 200 ]] || fail "the skill_load turn"
expect_in "in the sandbox, read-only, at /skills/dock-cli/" "$(tool_result)" "skill_load points at the skill's files"
echo "ok: a skill installed from the CLI is readable at /skills/<id>/ in the sandbox, and skill_load points there"
# D4: nothing under /skills can be written, as uid 1000 (the files' owner on the volume) or as root.
# Here the files are in a host folder the runner owns, not on the stack's volume (#663). Linux answers a write
# to a read-only mount with "read-only file system" only when the user could otherwise write the file, so for a
# runner other than uid 1000 the edit tool got EACCES and an append got "Permission denied". Every file is made
# writable by everyone first: uid 1000 can then write them, as it can on the volume, and only the read-only
# mount can stop the writes below.
find "${SKILL_FILES_HOST}/dock-cli" -type f -exec chmod a+w {} + || fail "making the skill's files writable for the read-only checks"
[[ -z "$(find "${SKILL_FILES_HOST}/dock-cli" -type f ! -perm -0222)" ]] || fail "a skill file is still not writable by everyone: $(ls -lR "${SKILL_FILES_HOST}/dock-cli")"
HASH_BEFORE="$(cd "${SKILL_FILES_HOST}" && find . -type f -exec shasum -a 256 {} + | sort | shasum -a 256)"
[[ "$(turn skills 'TOOL:write:{"path":"/skills/dock-cli/new.txt","content":"NOPE"}')" == 200 ]] || fail "the write-to-skills turn"
expect_in "read-only file system" "$(tool_result | tr 'A-Z' 'a-z')" "write under /skills"
[[ "$(turn skills 'TOOL:edit:{"path":"/skills/dock-cli/references/x.md","edits":[{"oldText":"SKILL-FILE-MARK","newText":"EDITED"}]}')" == 200 ]] || fail "the edit-in-skills turn"
R="$(tool_result | tr 'A-Z' 'a-z')"
[[ "${R}" == *"read-only file system"* || "${R}" == *"erofs"* || "${R}" == *"403"* ]] || fail "edit under /skills should fail read-only: ${R:0:300}"
[[ "$(turn skills 'TOOL:bash:{"command":"cd /skills/dock-cli; touch new 2>&1; echo x >> references/x.md 2>&1; rm references/x.md 2>&1; chmod 777 references/x.md 2>&1; mv references/x.md y 2>&1; ln -s /etc/passwd p 2>&1; mkdir /skills/new 2>&1; echo DONE"}')" == 200 ]] || fail "the bash write-attempts turn"
R="$(tool_result)"
expect_in "DONE" "${R}" "control: the write attempts all ran"
[[ "$(grep -c 'Read-only file system' <<<"${R}")" -ge 7 ]] || fail "every write attempt under /skills should say Read-only file system: ${R:0:800}"
docker exec -u 0 "${SANDBOX_ID}" sh -c 'touch /skills/dock-cli/root-was-here' 2>/dev/null && fail "root in the sandbox could write under /skills"
HASH_AFTER="$(cd "${SKILL_FILES_HOST}" && find . -type f -exec shasum -a 256 {} + | sort | shasum -a 256)"
[[ "${HASH_BEFORE}" == "${HASH_AFTER}" ]] || fail "the skill's files changed on the host after the write attempts"
[[ "$(cat "${SKILL_FILES_HOST}/dock-cli/references/x.md")" == "SKILL-FILE-MARK" ]] || fail "the skill's file changed"
echo "ok: write, edit, touch, append, rm, chmod, mv, ln and mkdir under /skills fail read-only, as uid 1000 and as root; the host's copy is unchanged"
# D5: scripts run through their interpreter, never directly (no exec bit).
[[ "$(turn skills 'TOOL:bash:{"command":"python3 /skills/dock-cli/scripts/hello.py; /skills/dock-cli/scripts/hello.sh; echo EXIT=$?"}')" == 200 ]] || fail "the scripts turn"
R="$(tool_result)"
expect_in "SKILL-SCRIPT-MARK" "${R}" "running a skill's script with python3"
expect_in "Permission denied" "${R}" "running a skill's script directly"
expect_out "DIRECT-RAN" "${R}" "running a skill's script directly"
echo "ok: a skill's script runs with its interpreter, and not directly"
# D6: uninstalled on the host, gone from /skills within a tick.
./scripts/mindstone skill uninstall dock-cli >/dev/null || fail "uninstalling the skill"
for _ in $(seq 1 20); do [[ ! -e "${SKILL_FILES_HOST}/dock-cli" ]] && break; sleep 0.5; done
[[ -z "$(docker exec -u 1000 "${SANDBOX_ID}" ls /skills)" ]] || fail "an uninstalled skill is still in /skills: $(docker exec -u 1000 "${SANDBOX_ID}" ls -la /skills)"
echo "ok: an uninstalled skill leaves /skills"
# D3b and D6 through the admin API (it needs gateway auth and an admin credential): install, read, uninstall.
export SANDBOX_SMOKE_TOKEN="sandbox-smoke-service-token-0123456789" SANDBOX_SMOKE_ADMIN_TOKEN="sandbox-smoke-admin-token-0123456789"
node -e 'const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json"; const c = JSON.parse(fs.readFileSync(p, "utf8")); c.gateway.auth = { mode: "token", tokenEnv: "SANDBOX_SMOKE_TOKEN" }; c.gateway.admin = { tokenEnv: "SANDBOX_SMOKE_ADMIN_TOKEN" }; fs.writeFileSync(p, JSON.stringify(c, null, 2));'
start_gateway "${TOKEN_FILE}"
API=(-H "Authorization: Bearer ${SANDBOX_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${SANDBOX_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
api() { curl -s -o "${TEMP_RUNTIME}/api.json" -w '%{http_code}' -X "$1" "${API[@]}" ${3:+-d "$3"} "http://127.0.0.1:${GATEWAY_PORT}$2"; }
[[ "$(api POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" == 200 ]] || fail "granting advanced settings: $(cat "${TEMP_RUNTIME}/api.json")"
API_DRAFT="{\"id\":\"dock-api\",\"label\":\"Dock API\",\"description\":\"From the admin API\",\"instructions\":\"Read references/y.md.\",\"files\":[{\"path\":\"references/y.md\",\"contentBase64\":\"$(printf 'API-SKILL-MARK' | base64 | tr -d '\n')\"}]}"
[[ "$(api POST /admin/skills/drafts "${API_DRAFT}")" == 200 ]] || fail "the API draft: $(cat "${TEMP_RUNTIME}/api.json")"
[[ "$(api POST /admin/skills/dock-api/install '{}')" == 200 ]] || fail "the API install: $(cat "${TEMP_RUNTIME}/api.json")"
[[ "$(docker exec -u 1000 "${SANDBOX_ID}" cat /skills/dock-api/references/y.md)" == "API-SKILL-MARK" ]] || fail "a skill installed through the admin API is not readable in the sandbox when the answer arrives"
[[ "$(api DELETE /admin/skills/dock-api)" == 200 ]] || fail "the API uninstall: $(cat "${TEMP_RUNTIME}/api.json")"
[[ -z "$(docker exec -u 1000 "${SANDBOX_ID}" ls /skills)" ]] || fail "a skill uninstalled through the admin API is still in /skills"
set_config "${SANDBOX_ON}"
start_gateway "${TOKEN_FILE}"
echo "ok: a skill installed through the admin API is in /skills when the answer arrives, and leaves it on uninstall"

# A delegated child (#177, #304) works in its parent conversation's folder: it reads the file the parent
# wrote. Self-delegation is offered when routing.delegation.agents names the agent.
set_delegation() { DELEGATION="$1" node -e 'const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json"; const c = JSON.parse(fs.readFileSync(p, "utf8")); if (process.env.DELEGATION) c.routing.delegation = JSON.parse(process.env.DELEGATION); else delete c.routing.delegation; fs.writeFileSync(p, JSON.stringify(c, null, 2));'; }
set_delegation '{"agents":["default"]}'
BEFORE_CHILD="$(wc -l <"${STUB_LOG}" | tr -d ' ')"
[[ "$(turn files 'TOOL:delegate:{"agent":"default","task":"TOOL:read:{\"path\":\"notes/a.txt\"}"}' 90)" == 200 ]] || fail "the delegating turn"
CHILD_READ="$(BEFORE="${BEFORE_CHILD}" node -e '
  const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").slice(Number(process.env.BEFORE)).map((l) => JSON.parse(l));
  const child = lines.filter((l) => !l.tools.includes("delegate") && l.messages.some((m) => m.role === "tool"));
  const text = (m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content);
  process.stdout.write(child.map((l) => l.messages.filter((m) => m.role === "tool").map(text).join("\n")).join("\n"));
' "${STUB_LOG}")"
[[ -n "${CHILD_READ}" ]] || fail "control: the delegated child never ran its read tool"
expect_in "SANDBOX-EDITED-MARK" "${CHILD_READ}" "a delegated child reading the file its parent wrote"
# A file the child shares is the parent conversation's: stored and audited under the parent's key.
[[ "$(turn files 'TOOL:delegate:{"agent":"default","task":"TOOL:share_file:{\"path\":\"notes/a.txt\"}"}' 90)" == 200 ]] || fail "the delegated share turn"
AUDIT_KEY="$(node -e '
  const fs = require("fs"); const path = require("path"); const files = [];
  const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (e.name === "audit.jsonl") files.push(p); } };
  walk(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone");
  const rows = files.flatMap((f) => fs.readFileSync(f, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l))).filter((r) => r.action === "file_stored" && r.name && r.name.endsWith("a.txt"));
  process.stdout.write(rows.length ? String(rows.at(-1).sessionKey) : "");
')"
[[ -n "${AUDIT_KEY}" ]] || fail "control: the child's share_file wrote no file_stored audit line"
[[ "${AUDIT_KEY}" != *":mindstone-delegate:"* ]] || fail "a file a child shared was audited under the child's key: ${AUDIT_KEY}"
set_delegation ''
echo "ok: a delegated child works in its parent conversation's sandbox folder, reads the file the parent wrote, and shares it as the parent conversation's"

# Output: past the head's 800 lines nothing is lost when nothing is dropped; past ~40 KB the tail and a
# note naming the full log come back, and the log holds everything.
[[ "$(turn out1 'TOOL:bash:{"command":"seq 1 1000"}')" == 200 ]] || fail "the 1000-line turn"
R="$(tool_result)"
expect_in $'\n1000' "${R}" "1000 lines (the last line)"
expect_in $'\n801\n' "${R}" "1000 lines (past the head)"
expect_out "omitted" "${R}" "1000 lines (nothing was dropped)"
[[ "$(turn out2 'TOOL:bash:{"command":"seq 1 100000"}')" == 200 ]] || fail "the 100000-line turn"
R="$(tool_result)"
expect_in $'\n100000' "${R}" "100000 lines (the last line)"
expect_in "omitted here; the full output is in /workspace/.mindstone/output/" "${R}" "100000 lines (the note)"
LOG="$(grep -o '/workspace/.mindstone/output/[^]]*\.log' <<<"${R}" | head -1)"
[[ "$(docker exec -u 1000 "${SANDBOX_ID}" sh -c "wc -l < '${LOG}'" | tr -d ' ')" == 100000 ]] || fail "the full output log should hold all 100000 lines: ${LOG}"
echo "ok: long output keeps its tail; past ~40 KB the head, a note and the tail come back, and the log has it all"
# A background job holding stdout open doesn't hold the call: it ends with the command.
START="$(date +%s)"
[[ "$(turn bg 'TOOL:bash:{"command":"sleep 300 & echo BACKGROUND-STARTED"}' 60)" == 200 ]] || fail "the background-job turn"
expect_in "BACKGROUND-STARTED" "$(tool_result)" "a background job"
(( $(date +%s) - START < 20 )) || fail "a background job holding stdout held the call for $(( $(date +%s) - START ))s"
! sandbox_exec "ps -eo cmd" | grep -q "^sleep 300" || fail "the background job outlived its command"
echo "ok: a background job doesn't hold the call, and ends with its command"
# A quiet command gets a heartbeat (the gateway's fetch gives up after 300 s of silence).
HB="$(curl -s -m 40 -X POST -H "authorization: Bearer ${SANDBOX_TOKEN}" "http://127.0.0.1:${RELAY_PORT}/v1/exec" -d '{"command":"sleep 17; echo QUIET-DONE","cwd":"/workspace/hb"}')"
grep -q '"k":1' <<<"${HB}" || fail "a quiet command got no heartbeat: ${HB}"
grep -q '"exit":0' <<<"${HB}" || fail "the quiet command did not finish: ${HB}"
echo "ok: a quiet command gets a heartbeat"
# Images read as images; ~ is the sandbox's home in the file tools, as in bash.
docker exec -u 1000 "${SANDBOX_ID}" sh -c "mkdir -p /workspace/img && echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg== | base64 -d > /workspace/img/dot.png"
[[ "$(turn img 'TOOL:read:{"path":"/workspace/img/dot.png"}')" == 200 ]] || fail "the image turn"
tail -1 "${STUB_LOG}" | grep -q 'image/png' || fail "an image should reach the model as an image: $(tail -1 "${STUB_LOG}" | head -c 600)"
echo "ok: an image reads as an image"
[[ "$(turn tilde 'TOOL:write:{"path":"~/tilde-check.txt","content":"TILDE-MARK"}')" == 200 ]] || fail "the ~ write turn"
[[ "$(turn tilde 'TOOL:bash:{"command":"cat ~/tilde-check.txt"}')" == 200 ]] || fail "the ~ bash turn"
expect_in "TILDE-MARK" "$(tool_result)" "~ in write and in bash"
echo "ok: ~ is the sandbox's home in the file tools and in bash"

# The reaper's start-up decision (#848): in the stack the server is docker-init's child, so it reaps.
dc logs sandbox 2>&1 | grep -qF "[mindstone-sandbox] reaping on (a child of docker-init, which is PID 1)" \
  || fail "the sandbox should log reaping on as docker-init's child: $(dc logs sandbox 2>&1 | grep 'reaping' | head -3)"
echo "ok: the sandbox reaps, as docker-init's child"
# A process that leaves the command's process group (setsid) is killed when the command ends.
# The command waits until the process has its own session (or the command's group kill would beat
# setsid to it and the leg would prove nothing), and shows it running there as a control.
[[ "$(turn setsid 'TOOL:bash:{"command":"setsid sleep 7777 > /dev/null 2>&1 < /dev/null & sleep 0.5; ps -eo pid,sid,cmd | awk \"\\$3 == \\\"sleep\\\" && \\$4 == 7777 && \\$1 == \\$2 { print \\\"OWN-SESSION\\\" }\"; echo SETSID-STARTED"}')" == 200 ]] || fail "the setsid turn"
expect_in "SETSID-STARTED" "$(tool_result)" "setsid"
expect_in "OWN-SESSION" "$(tool_result)" "control: the setsid process was running in a session of its own when the command ended"
sleep 1
! sandbox_exec "ps -eo cmd" | grep -q "^sleep 7777" || fail "a setsid process outlived its command"
echo "ok: a process in a session of its own ends with its command"
# A process no command started is left alone when a command ends (#659): here a `docker exec` process, whose parent is 0
# in the container, as the health check's and an admin's shell are. Plain `docker exec`, with no -u, so it runs as the
# image's user (uid 1000), as the health check does: the server has no capabilities and could never kill a process run
# with `docker exec -u 0`, so with -u 0 this leg would pass on the old reaper too.
DOCKER_EXEC_SLEEP='^ *0 +1000 +sleep 60$'
docker exec -d "${SANDBOX_ID}" sleep 60
for _ in $(seq 1 20); do sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DOCKER_EXEC_SLEEP}" && break; sleep 0.25; done
sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DOCKER_EXEC_SLEEP}" || fail "control: the docker exec sleep 60 is not running as uid 1000 with parent 0: $(sandbox_exec 'ps -eo ppid,uid,cmd')"
REAP_PROBE="$(curl -s -m 30 -X POST -H "authorization: Bearer ${SANDBOX_TOKEN}" "http://127.0.0.1:${RELAY_PORT}/v1/exec" -d '{"command":"echo REAP-PROBE","cwd":"/workspace/reap"}')"
grep -q '"exit":0' <<<"${REAP_PROBE}" || fail "the command after the docker exec did not finish: ${REAP_PROBE}"
sleep 1.5 # past the reaper's passes (at most 5, 20 ms apart, with their reads)
sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DOCKER_EXEC_SLEEP}" || fail "a docker exec process (sleep 60, started before the command) was killed when the command ended"
echo "ok: a docker exec process started before a command is still running after it"
# The same for one started while a command runs, as the health check does every 10 s: the server's start bound can't
# keep it (it started after the server, and after the command), only its parent of 0 can. Plain `docker exec` again.
DURING_SLEEP='^ *0 +1000 +sleep 61$'
curl -s -m 30 -X POST -H "authorization: Bearer ${SANDBOX_TOKEN}" "http://127.0.0.1:${RELAY_PORT}/v1/exec" -d '{"command":"sleep 3; echo LONG-DONE","cwd":"/workspace/reap"}' >"${TEMP_RUNTIME}/long.ndjson" &
LONG_CURL=$!
for _ in $(seq 1 20); do sandbox_exec "ps -eo uid,cmd" | grep -Eq '^ *1000 +sleep 3$' && break; sleep 0.1; done
sandbox_exec "ps -eo uid,cmd" | grep -Eq '^ *1000 +sleep 3$' || fail "control: the long command was not running"
docker exec -d "${SANDBOX_ID}" sleep 61
for _ in $(seq 1 20); do sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DURING_SLEEP}" && break; sleep 0.1; done
sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DURING_SLEEP}" || fail "control: the docker exec sleep 61 is not running as uid 1000 with parent 0: $(sandbox_exec 'ps -eo ppid,uid,cmd')"
sandbox_exec "ps -eo uid,cmd" | grep -Eq '^ *1000 +sleep 3$' || fail "control: the docker exec sleep 61 did not start while the long command ran"
wait "${LONG_CURL}" || fail "the long command's call failed"
grep -q '"exit":0' "${TEMP_RUNTIME}/long.ndjson" || fail "the long command did not finish: $(cat "${TEMP_RUNTIME}/long.ndjson")"
sleep 1.5 # past the reaper's passes (at most 5, 20 ms apart, with their reads)
sandbox_exec "ps -eo ppid,uid,cmd" | grep -Eq "${DURING_SLEEP}" || fail "a docker exec process (sleep 61, started while a command ran) was killed when the command ended"
echo "ok: a docker exec process started during a command is still running after it"
# Invalid UTF-8 (each byte decodes to three) doesn't push Pi past its spill limit onto the gateway's disk.
SPILL_DIR="$(node -e 'console.log(require("os").tmpdir())')"
spills() { find "${SPILL_DIR}" -maxdepth 1 -name 'pi-bash-*' 2>/dev/null | wc -l | tr -d ' '; }
SPILLS_BEFORE="$(spills)"
[[ "$(turn bytes 'TOOL:bash:{"command":"head -c 120000 /dev/zero | tr \"\\000\" \"\\377\""}')" == 200 ]] || fail "the invalid-bytes turn"
[[ "$(spills)" == "${SPILLS_BEFORE}" ]] || fail "sandbox output spilled to a temp file on the gateway (${SPILL_DIR})"
echo "ok: invalid bytes don't spill sandbox output onto the gateway's disk"
# The workspace has a fixed size: filling it fails in the sandbox and touches no disk outside.
[[ "$(turn fill 'TOOL:bash:{"command":"dd if=/dev/zero of=/workspace/fill bs=1M count=200 2>&1; rm -f /workspace/fill"}' 120)" == 200 ]] || fail "the disk-fill turn"
expect_in "No space left" "$(tool_result)" "filling the workspace"
echo "ok: the workspace has a fixed size (filling it fails with no space left)"

# share_file (#219): a sandbox file is copied into the gateway's store; the model gets the gateway's line
# with the download link; the stored bytes are the sandbox file's; a file over 50 MB is refused.
docker exec -u 1000 "${SANDBOX_ID}" sh -c "mkdir -p /workspace/share && printf 'SHARED-REPORT-MARK\n' > /workspace/share/report.md && head -c 52428900 /dev/zero > /workspace/share/huge.zip"
[[ "$(turn share 'TOOL:share_file:{"path":"/workspace/share/report.md"}')" == 200 ]] || fail "the share_file turn"
R="$(tool_result)"
SHARED_ID="$(grep -oE '/api/mindstone/files/[0-9a-f]{32}/report\.md' <<<"${R}" | head -1 | cut -d/ -f5)"
[[ -n "${SHARED_ID}" ]] || fail "share_file should answer with the gateway's line and link: ${R:0:400}"
expect_in "Put this Markdown link in your reply exactly as written, not inside code or backticks: [report.md](/api/mindstone/files/${SHARED_ID}/report.md)" "${R}" "share_file gives a ready Markdown link"
[[ "$(cat "${TEMP_RUNTIME}/mindstone/files/${SHARED_ID}/blob")" == "SHARED-REPORT-MARK" ]] || fail "the stored file isn't the sandbox's"
grep -q '"kind": "sandbox"' "${TEMP_RUNTIME}/mindstone/files/${SHARED_ID}/meta.json" || fail "the stored file's source should be the sandbox"
FILES_BEFORE="$(ls "${TEMP_RUNTIME}/mindstone/files" | wc -l | tr -d ' ')"
[[ "$(turn share2 'TOOL:share_file:{"path":"/workspace/share/huge.zip"}' 120)" == 200 ]] || fail "the oversized share_file turn"
expect_in "larger than" "$(tool_result)" "share_file over 50 MB (refused by the sandbox or by the store)"
[[ "$(ls "${TEMP_RUNTIME}/mindstone/files" | wc -l | tr -d ' ')" == "${FILES_BEFORE}" ]] || fail "a refused share_file left a file in the store"
docker exec -u 1000 "${SANDBOX_ID}" rm -f /workspace/share/huge.zip
echo "ok: share_file stores a sandbox file and answers with the download link; over 50 MB is refused"

# Stop: the turn's client goes away while `sleep 600` runs; the command's process group must die.
SLEEP_TAG="$((RANDOM + 600000))"
# curl itself in the background (not a subshell around it), so killing it closes the connection.
STOP_BODY="$(CONTENT="TOOL:bash:{\"command\":\"sleep ${SLEEP_TAG}\"}" node -e 'console.log(JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: process.env.CONTENT }] }))')"
curl -s -m 120 -o /dev/null "http://127.0.0.1:${GATEWAY_PORT}/v1/chat/completions" -H 'content-type: application/json' \
  -H 'x-mindstone-user-id: smoke-admin' -H 'x-mindstone-user-role: admin' -H 'x-mindstone-conversation-id: stop' -d "${STOP_BODY}" &
TURN_PID=$!
for _ in $(seq 1 40); do sandbox_exec "ps -eo cmd" | grep -q "^sleep ${SLEEP_TAG}" && break; sleep 0.25; done
sandbox_exec "ps -eo cmd" | grep -q "^sleep ${SLEEP_TAG}" || fail "control: the sleep never started in the sandbox, so the stop leg proves nothing"
kill "${TURN_PID}" 2>/dev/null || true
wait "${TURN_PID}" 2>/dev/null || true
for _ in $(seq 1 40); do sandbox_exec "ps -eo cmd" | grep -q "^sleep ${SLEEP_TAG}" || break; sleep 0.25; done
! sandbox_exec "ps -eo cmd" | grep -q "^sleep ${SLEEP_TAG}" || fail "a stopped turn left its sleep running in the sandbox"
echo "ok: stopping the turn kills its command in the sandbox"

# --- Fail closed -------------------------------------------------------------------
LOCAL_MARK="${TEMP_RUNTIME}/LOCAL-MARK"
# A wrong token: the sandbox refuses, nothing runs anywhere.
WRONG_TOKEN="${TEMP_RUNTIME}/wrong-token"
node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))' >"${WRONG_TOKEN}"
start_gateway "${WRONG_TOKEN}"
[[ "$(turn wrongtoken "TOOL:bash:{\"command\":\"touch ${LOCAL_MARK}; touch /workspace/WRONG-TOKEN-RAN\"}")" == 200 ]] || fail "the wrong-token turn"
expect_in "unauthorized" "$(tool_result)" "a wrong token"
[[ ! -e "${LOCAL_MARK}" ]] || fail "a wrong token ran the command on the gateway"
sandbox_exec 'test ! -e /workspace/WRONG-TOKEN-RAN' || fail "a wrong token ran the command in the sandbox"
echo "ok: a wrong token runs nothing"
# A missing token file: the turn is refused before the model is asked.
start_gateway "${TEMP_RUNTIME}/no-such-token"
BEFORE="$(wc -l <"${STUB_LOG}")"
STATUS="$(turn notoken "TOOL:bash:{\"command\":\"touch ${LOCAL_MARK}\"}")"
[[ "$(wc -l <"${STUB_LOG}")" == "${BEFORE}" ]] || fail "a missing token file should refuse the turn before the model is asked (status ${STATUS})"
[[ ! -e "${LOCAL_MARK}" ]] || fail "a missing token ran the command on the gateway"
# The client gets the gateway's usual routing error; the reason is in the conversation's transcript.
grep -rqs "sandbox: the token file ${TEMP_RUNTIME}/no-such-token can't be read" "${TEMP_RUNTIME}/mindstone" || fail "the transcript should record that the token file can't be read"
echo "ok: a missing token file refuses the turn (status ${STATUS})"
# An unreachable sandbox: the tool fails; nothing runs on the gateway.
start_gateway "${TOKEN_FILE}"
dc stop relay >/dev/null 2>&1
[[ "$(turn down "TOOL:bash:{\"command\":\"touch ${LOCAL_MARK}\"}")" == 200 ]] || fail "the unreachable-sandbox turn"
expect_in "can't be reached" "$(tool_result)" "an unreachable sandbox"
[[ ! -e "${LOCAL_MARK}" ]] || fail "an unreachable sandbox ran the command on the gateway"
[[ "$(turn down2 'TOOL:read:{"path":"'"${AUTH_FILE}"'"}')" == 200 ]] || fail "the unreachable-sandbox read turn"
expect_out "GATEWAY-AUTH-SECRET" "$(tool_result)" "read with the sandbox down"
echo "ok: an unreachable sandbox runs nothing, and read never falls back to the gateway's disk"

kill "${GATEWAY_PID}" 2>/dev/null || true; wait "${GATEWAY_PID}" 2>/dev/null || true; GATEWAY_PID=""

# --- Who gets the sandbox, and the guard ----------------------------------------
node --input-type=module <<'NODE' || fail "runner options and the guard"
import { assertSandboxTools, gatewaySandboxOptions, piSessionRunnerOptions, sandboxWorkdirForSession } from "./packages/mindstone-gateway/dist/index.js";
const bad = [];
const on = { routing: { mode: "pi-session", pi: { builtinTools: ["bash"], gatewayBuiltinTools: ["read", "bash"] } }, sandbox: { enabled: true, url: "http://sandbox:8080", tokenFile: "/x" } };
const owner = piSessionRunnerOptions(on, "owner");
if (JSON.stringify(owner.sandbox?.tools) !== '["read","bash"]') bad.push("owner sandbox tools should follow gatewayBuiltinTools: " + JSON.stringify(owner.sandbox));
for (const [label, o] of [["tool sender", piSessionRunnerOptions(on, "non_owner", true)], ["guest", piSessionRunnerOptions(on, "non_owner")], ["tenant", piSessionRunnerOptions(on, "tenant", true)]]) {
  if (o.sandbox) bad.push(`a ${label} turn got the sandbox`);
  if (JSON.stringify(o.builtinTools) !== "[]") bad.push(`a ${label} turn got built-ins in sandbox mode: ${JSON.stringify(o.builtinTools)}`);
}
if (JSON.stringify(gatewaySandboxOptions({ sandbox: { enabled: true } }, {}).tools) !== '["read","bash","edit","write"]') bad.push("gatewayBuiltinTools unset should give all four in the sandbox");
if (JSON.stringify(gatewaySandboxOptions({ routing: { pi: { gatewayBuiltinTools: [] } }, sandbox: { enabled: true } }, {}).tools) !== "[]") bad.push("gatewayBuiltinTools [] should give none");
if (piSessionRunnerOptions({ ...on, sandbox: { enabled: "true" } }, "owner").sandbox) bad.push("sandbox.enabled as a string should not turn it on");
const a = sandboxWorkdirForSession("agent:x:../../etc"), b = sandboxWorkdirForSession("agent:x:__.._etc");
if (!a.startsWith("/workspace/") || a.includes("..") || a.split("/").length !== 3) bad.push("a session key climbs out of the workspace: " + a);
if (a === b) bad.push("two session keys share a folder");
// The guard.
const def = (name) => ({ name });
const mine = [def("bash"), def("read")];
const session = (tools, defs = new Map(mine.map((d) => [d.name, d]))) => ({ getAllTools: () => tools, getToolDefinition: (n) => defs.get(n) });
const sdk = (name) => ({ name, sourceInfo: { source: "sdk", path: `<sdk:${name}>` } });
const names = ["read", "bash", "powershell", "edit", "write", "grep", "find", "ls"];
const throws = (label, fn) => { try { fn(); bad.push(`guard: ${label} did not throw`); } catch (e) { if (!/sandbox/.test(e.message)) bad.push(`guard: ${label}: wrong error ${e.message}`); } };
throws("a built-in bash", () => assertSandboxTools(session([{ name: "bash", sourceInfo: { source: "builtin", path: "<builtin:bash>" } }, sdk("read")]), mine, names));
throws("an extension's bash", () => assertSandboxTools(session([{ name: "bash", sourceInfo: { source: "extension", path: "/x/ext.ts" } }, sdk("read")]), mine, names));
throws("another object named bash", () => assertSandboxTools(session([sdk("bash"), sdk("read")], new Map([["bash", def("bash")], ["read", mine[1]]])), mine, names));
throws("a missing sandbox tool", () => assertSandboxTools(session([sdk("bash")]), mine, names));
throws("an extra built-in name", () => assertSandboxTools(session([sdk("bash"), sdk("read"), sdk("write")]), mine, names));
throws("no getToolDefinition", () => assertSandboxTools({ getAllTools: () => [] }, mine, names));
try { assertSandboxTools(session([sdk("bash"), sdk("read"), { name: "mcp_x_y", sourceInfo: { source: "extension" } }]), mine, names); } catch (e) { bad.push("guard: the right tools were refused: " + e.message); }
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: only the owner's turns get the sandbox, other turns get no built-ins; workdirs stay in the workspace; the guard refuses anything but the sandbox's own tools");
NODE

echo "Sandboxed shell smoke test passed."
