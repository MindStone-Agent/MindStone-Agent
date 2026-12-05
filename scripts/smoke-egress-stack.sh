#!/usr/bin/env bash
set -euo pipefail

# The sandbox's egress through the real stack (#220). Needs Docker with Compose and a route to the
# internet. Runs the sandbox and the egress proxy from deploy/docker/compose.yml (their real
# definitions and networks), with the allow-list on a host folder the proxy mounts read-only, and
# runs commands in the sandbox through its exec server, as the gateway does.
#
# The proof:
#   - compose: the proxy is read-only, unprivileged, limited, on the internal network and the
#     outbound one; it mounts the allow-list read-only; the sandbox is never on outbound; the image
#     is pinned;
#   - with an empty list, HTTPS and HTTP from the sandbox are refused by the proxy, and the refusal
#     never repeats the path or query; going around the proxy reaches nothing;
#   - once a name is listed, the same command gets through, and package indexes answer (pypi, npm);
#   - a listed name that resolves to the host or the stack is still refused;
#   - installs work (#309): pip install (to the user site), a venv, npm install with npx, npm install -g,
#     and what they install runs by name; /workspace allows exec but keeps nosuid and nodev, /tmp stays
#     noexec;
#   - the proxy logs one JSON line per decision;
#   - the allow-list volume, created by the proxy mounting it first, is writable by the gateway's uid.
# Binds the relay on base+63.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-egress-stack-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
RELAY_PORT="$((SMOKE_PORT_BASE + 63))"
PROJECT="msegsmoke$$"
COMPOSE_DIR="${TEMP_RUNTIME}/compose"

if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose); elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose); else echo "FAIL: Docker Compose is needed" >&2; exit 1; fi
dc() { (cd "${COMPOSE_DIR}" && MINDSTONE_SANDBOX_WORKSPACE_SIZE=64m MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" RELAY_PORT="${RELAY_PORT}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml -f smoke.yml "$@"); }
cleanup() {
  dc down -v --remove-orphans >/dev/null 2>&1 || true
  [[ -n "${KEEP_SMOKE_RUNTIME:-}" ]] || rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- egress log tail ---" >&2; dc logs --no-color --tail 15 egress >&2 2>/dev/null || true; exit 1; }

cd "${PROJECT_ROOT}"
echo "== Sandbox egress through the stack =="
mkdir -p "${COMPOSE_DIR}"
cp deploy/docker/compose.yml "${COMPOSE_DIR}/compose.yml"
: >"${COMPOSE_DIR}/gateway.env"; : >"${COMPOSE_DIR}/console.env"; : >"${COMPOSE_DIR}/search.env"; : >"${COMPOSE_DIR}/librechat.yaml"
RELAY_IMAGE="$(sed -n 's/^FROM \([^ ]*\).*/\1/p' sandbox/Dockerfile | head -1)"
# The relay reaches the sandbox's exec server, as the gateway does. The list is written into the
# stack's egress-config volume as uid 1000, as the gateway writes it; the proxy mounts it read-only.
cat >"${COMPOSE_DIR}/smoke.yml" <<YAML
services:
  relay:
    image: ${RELAY_IMAGE}
    command: ["node", "-e", "const net = require('net'); net.createServer((c) => { const u = net.connect(8080, 'sandbox'); c.pipe(u); u.pipe(c); c.on('close', () => u.destroy()); u.on('close', () => c.destroy()); c.on('error', () => u.destroy()); u.on('error', () => c.destroy()); }).listen(8080, '0.0.0.0');"]
    networks: [sandbox, relay]
    ports: ["127.0.0.1:\${RELAY_PORT}:8080"]
  egress:
    # As Docker Desktop gives every container: the host's name, so the "resolves to the host" check
    # runs on Linux Docker Engine too.
    extra_hosts: ["host.docker.internal:host-gateway"]
networks:
  relay: {}
YAML

# --- The compose definition -------------------------------------------------------
(cd "${COMPOSE_DIR}" && MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" "${COMPOSE[@]}" -p "${PROJECT}" -f compose.yml config --format json) >"${TEMP_RUNTIME}/compose.json" || fail "docker compose config"
node - "${TEMP_RUNTIME}/compose.json" sandbox/egress/Dockerfile <<'NODE' || fail "the compose definition"
const fs = require("fs");
const c = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const bad = [];
const e = c.services.egress;
if (!e) bad.push("no egress service");
else {
  if (e.read_only !== true) bad.push("egress root is not read-only");
  if (JSON.stringify(e.cap_drop) !== '["ALL"]') bad.push("egress keeps capabilities");
  if (e.cap_add?.length) bad.push("egress adds capabilities");
  if (!(e.security_opt ?? []).includes("no-new-privileges:true")) bad.push("egress allows new privileges");
  if (e.user !== "1000:1000") bad.push("egress user is not 1000:1000");
  if (e.privileged) bad.push("egress is privileged");
  if (!(e.pids_limit > 0) || !(Number(e.mem_limit) > 0) || !(e.cpus > 0)) bad.push("egress has no process, memory or CPU limit");
  if (JSON.stringify(Object.keys(e.networks ?? {}).sort()) !== '["outbound","sandbox"]') bad.push("egress networks: " + JSON.stringify(Object.keys(e.networks ?? {})));
  if (e.ports?.length) bad.push("egress publishes ports");
  const vols = (e.volumes ?? []).map((v) => `${v.source}:${v.target}:${v.read_only === true}`);
  if (JSON.stringify(vols) !== JSON.stringify(["egress-config:/run/mindstone-egress:true"])) bad.push("egress mounts: " + JSON.stringify(vols));
}
if (Object.keys(c.services.sandbox?.networks ?? {}).includes("outbound")) bad.push("the sandbox is on the outbound network");
for (const [name, svc] of Object.entries(c.services)) if (name !== "egress" && Object.keys(svc.networks ?? {}).includes("outbound")) bad.push(`${name} is on the outbound network`);
if (c.networks?.outbound?.internal === true) bad.push("the outbound network is internal, so nothing can get out");
if (c.networks?.sandbox?.internal !== true) bad.push("the sandbox network is not internal");
const gatewayVols = (c.services.gateway?.volumes ?? []).filter((v) => v.target === "/home/node/.mindstone-egress");
if (gatewayVols.length !== 1 || gatewayVols[0].source !== "egress-config" || gatewayVols[0].read_only === true) bad.push("the gateway does not write the egress-config volume: " + JSON.stringify(gatewayVols));
if (c.services.gateway?.environment?.MINDSTONE_EGRESS_ALLOW_FILE !== "/home/node/.mindstone-egress/allow.json") bad.push("the gateway is not told where to write the allow-list");
if (c.services.sandbox?.environment?.MINDSTONE_SANDBOX_EGRESS_PROXY !== "http://egress:3128") bad.push("the sandbox is not told about the proxy");
const tmpfs = c.services.sandbox?.tmpfs ?? [];
const ws = tmpfs.find((t) => t.startsWith("/workspace:")) ?? "";
const tmp = tmpfs.find((t) => t.startsWith("/tmp:")) ?? "";
for (const opt of ["exec", "nosuid", "nodev"]) if (!ws.split(/[:,]/).includes(opt)) bad.push(`/workspace is not mounted ${opt}: ${ws}`);
if (tmp.split(/[:,]/).includes("exec")) bad.push(`/tmp allows exec: ${tmp}`);
if (!/^FROM \S+@sha256:[0-9a-f]{64}\s*$/m.test(fs.readFileSync(process.argv[3], "utf8"))) bad.push("sandbox/egress/Dockerfile's base image is not pinned by digest");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: compose: the proxy is read-only, unprivileged, limited, on sandbox and outbound only, mounts its list read-only; only it is on outbound; the gateway writes the list; the image is pinned");
NODE

# --- Start the sandbox, the proxy and the relay ---------------------------------------
SANDBOX_TOKEN="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
dc build sandbox egress >"${TEMP_RUNTIME}/build.log" 2>&1 || { tail -20 "${TEMP_RUNTIME}/build.log" >&2; fail "building the images"; }
docker volume create "${PROJECT}_sandbox-token" >/dev/null
printf '%s\n' "${SANDBOX_TOKEN}" | docker run --rm -i --user 1000:1000 -v "${PROJECT}_sandbox-token:/run/mindstone-sandbox" --entrypoint sh "${PROJECT}-sandbox" -c 'cat > /run/mindstone-sandbox/token && chmod 600 /run/mindstone-sandbox/token' || fail "writing the sandbox token"
# The proxy first, so it creates the allow-list volume: the gateway's uid must still be able to write it.
dc up -d egress >"${TEMP_RUNTIME}/up.log" 2>&1 || { cat "${TEMP_RUNTIME}/up.log" >&2; fail "starting the proxy"; }
allow() {
  node -e 'process.stdout.write(JSON.stringify({ allow: process.argv.slice(1) }) + "\n")' "$@" \
    | docker run --rm -i --user 1000:1000 -v "${PROJECT}_egress-config:/run/mindstone-egress" --entrypoint sh "${PROJECT}-egress" -c 'cat > /run/mindstone-egress/.allow.tmp && chmod 644 /run/mindstone-egress/.allow.tmp && mv /run/mindstone-egress/.allow.tmp /run/mindstone-egress/allow.json' \
    || fail "the gateway's uid could not write the allow-list volume"
  sleep 1
}
allow
dc up -d sandbox relay >>"${TEMP_RUNTIME}/up.log" 2>&1 || { cat "${TEMP_RUNTIME}/up.log" >&2; fail "starting the stack"; }
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${RELAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${RELAY_PORT}/health" >/dev/null || fail "the sandbox did not answer through the relay"
EGRESS_ID="$(dc ps -q egress)"
[[ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}} {{.Config.User}}' "${EGRESS_ID}")" == "true 1000:1000" ]] || fail "the running proxy is not read-only as uid 1000"

# A command in the sandbox through its exec server, as the gateway runs one: its output, then EXIT=<code>.
run() {
  local body
  body="$(node -e 'console.log(JSON.stringify({ command: process.argv[1], cwd: "/workspace" }))' "$1")"
  curl -s -m 90 -X POST -H "authorization: Bearer ${SANDBOX_TOKEN}" "http://127.0.0.1:${RELAY_PORT}/v1/exec" -d "${body}" | node -e '
let raw = ""; process.stdin.on("data", (c) => (raw += c)).on("end", () => {
  let out = ""; let exit = "?";
  for (const line of raw.split("\n").filter(Boolean)) { const v = JSON.parse(line); if (v.o) out += Buffer.from(v.o, "base64").toString("utf8"); if ("exit" in v) exit = v.exit; if ("timeout" in v) exit = "timeout"; }
  process.stdout.write(out + "\nEXIT=" + exit + "\n");
});'
}

# --- Nothing listed: refused ------------------------------------------------------------
R="$(run 'env | grep -c -i "^https_proxy=http://egress:3128"; curl -sS -m 15 -o /dev/null -w "%{http_code}" https://example.com; echo " CODE=$?"')"
grep -q "^2$" <<<"${R}" || fail "the sandbox's commands should be given the proxy (HTTPS_PROXY and https_proxy): ${R}"
grep -q "CODE=56" <<<"${R}" || fail "HTTPS to an unlisted name should be refused by the proxy (curl 56, CONNECT 403): ${R}"
R="$(run 'curl -sS -m 15 "http://example.com/secret-path?token=SECRET-QUERY-55"')"
grep -q "not on the sandbox's egress allow-list" <<<"${R}" || fail "plain HTTP to an unlisted name should be refused by the proxy, saying so: ${R}"
grep -q "secret-path\|SECRET-QUERY" <<<"${R}" && fail "the refusal repeats the path or query: ${R}"
R="$(run 'curl -sS -m 8 --noproxy "*" https://example.com -o /dev/null; echo "AROUND=$?"; getent hosts example.com; echo "DNS=$?"')"
grep -q "AROUND=0" <<<"${R}" && fail "going around the proxy reached the internet: ${R}"
grep -q "DNS=0" <<<"${R}" && fail "the sandbox resolved an outside name itself: ${R}"
echo "ok: with nothing listed, HTTPS and HTTP are refused by the proxy, the refusal keeps the path and query out, and going around the proxy reaches nothing"

# --- Listed: through --------------------------------------------------------------------
allow example.com pypi.org registry.npmjs.org host.docker.internal
R="$(run 'curl -sS -m 30 https://example.com')"
grep -q "Example Domain" <<<"${R}" || fail "HTTPS to a listed name should get through: ${R}"
R="$(run 'curl -sS -m 30 http://example.com/')"
grep -q "Example Domain" <<<"${R}" || fail "plain HTTP to a listed name should get through: ${R}"
R="$(run 'curl -sS -m 30 https://pypi.org/simple/requests/ | head -c 400')"
grep -qi "requests" <<<"${R}" || fail "pip's index should answer once pypi.org is listed: ${R}"
R="$(run 'cd /tmp && npm view left-pad version --cache /tmp/npm-cache 2>&1 | tail -1')"
grep -Eq "^[0-9]+\.[0-9]+\.[0-9]+" <<<"${R}" || fail "npm's registry should answer once registry.npmjs.org is listed: ${R}"
R="$(run 'curl -sS -m 15 https://files.pythonhosted.org -o /dev/null; echo " CODE=$?"')"
grep -q "CODE=56" <<<"${R}" || fail "a name not listed (files.pythonhosted.org) should still be refused: ${R}"
echo "ok: once listed, HTTPS and HTTP get through, and pip's and npm's indexes answer; other names are still refused"

# --- Installs (#309) ----------------------------------------------------------------------
allow pypi.org files.pythonhosted.org registry.npmjs.org host.docker.internal
R="$(run 'grep " /workspace " /proc/mounts; grep " /tmp " /proc/mounts; cp /bin/true /tmp/t && /tmp/t; echo "TMPEXEC=$?"')"
grep " /workspace " <<<"${R}" | grep -q "noexec" && fail "/workspace is still noexec: ${R}"
grep " /workspace " <<<"${R}" | grep -q "nosuid,nodev" || fail "/workspace lost nosuid or nodev: ${R}"
grep -q "TMPEXEC=126" <<<"${R}" || fail "/tmp should stay noexec: ${R}"
R="$(run 'pip install --quiet --no-warn-script-location cowsay 2>&1 | tail -2; command -v cowsay; cowsay -t PIP-INSTALLED')"
grep -q "/workspace/.local/bin/cowsay" <<<"${R}" || fail "pip install should put cowsay in ~/.local/bin on PATH: ${R}"
grep -q "PIP-INSTALLED" <<<"${R}" || fail "the program pip installed should run by name: ${R}"
R="$(run 'python3 -m venv /workspace/venv-smoke && /workspace/venv-smoke/bin/pip install --quiet semver 2>&1 | tail -2; /workspace/venv-smoke/bin/pysemver check 1.2.3; echo "VENV=$?"')"
grep -q "VENV=0" <<<"${R}" || fail "a venv should install and run its scripts: ${R}"
R="$(run 'mkdir -p /workspace/npm-smoke && cd /workspace/npm-smoke && npm install --silent --no-audit --no-fund cowsay 2>&1 | tail -2; npx --no-install cowsay NPX-RAN')"
grep -q "NPX-RAN" <<<"${R}" || fail "npx should run a program npm installed in the project: ${R}"
R="$(run 'npm install -g --silent --no-audit --no-fund semver 2>&1 | tail -2; command -v semver; semver 1.2.3')"
grep -q "/workspace/.npm-global/bin/semver" <<<"${R}" || fail "npm install -g should put semver in the workspace's npm prefix, on PATH: ${R}"
grep -q "^1.2.3$" <<<"${R}" || fail "the program npm installed globally should run by name: ${R}"
echo "ok: installs work: pip (user site), a venv, npm with npx, npm -g, each runs by name; /workspace allows exec but stays nosuid,nodev; /tmp stays noexec"

# --- Listed, but private: refused ---------------------------------------------------------
R="$(run 'curl -sS -m 15 http://host.docker.internal/')"
grep -q "resolves to a private or reserved address" <<<"${R}" || fail "a listed name that resolves to the host should be refused: ${R}"
echo "ok: a listed name that resolves to the host is refused"

# --- The decisions are logged -------------------------------------------------------------
dc logs --no-color egress >"${TEMP_RUNTIME}/egress.log" 2>&1
node - "${TEMP_RUNTIME}/egress.log" <<'NODE' || fail "the proxy's log"
const lines = require("fs").readFileSync(process.argv[2], "utf8").split("\n").map((l) => l.replace(/^[^{]*/, "")).filter((l) => l.startsWith("{")).map((l) => JSON.parse(l));
const allowed = lines.filter((l) => l.decision === "allowed").map((l) => l.host);
const refused = lines.filter((l) => l.decision === "refused").map((l) => l.host);
const bad = [];
for (const host of ["example.com", "pypi.org", "registry.npmjs.org"]) if (!allowed.includes(host)) bad.push(`no allowed line for ${host}`);
for (const host of ["example.com", "files.pythonhosted.org", "host.docker.internal"]) if (!refused.includes(host)) bad.push(`no refused line for ${host}`);
if (JSON.stringify(lines).includes("SECRET-QUERY")) bad.push("the log holds a request's query");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: the proxy logs one line per decision, without paths or queries");
NODE
echo "Sandbox egress smoke test passed."
