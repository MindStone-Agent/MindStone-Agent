#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cd "$ROOT"
export MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/runtime"
./scripts/init-runtime.sh >/tmp/mindstone-agent-doctor-init.log

output="$(./scripts/mindstone doctor)"
printf '%s\n' "$output"

grep -q "MindStone-Agent doctor" <<<"$output"
grep -q "session.mode" <<<"$output"
grep -q "gateway.endpoint" <<<"$output"
grep -q "gateway.auth" <<<"$output"
grep -q "gateway.http" <<<"$output"
grep -q "webchat.shell" <<<"$output"
grep -q "webchat.session" <<<"$output"
grep -q "routing.mode" <<<"$output"
grep -q "piSession.safety" <<<"$output"
grep -q "Result: ok" <<<"$output"

status_output="$(./scripts/mindstone status)"
printf '%s\n' "$status_output"
grep -q "Gateway: http://127.0.0.1:19789" <<<"$status_output"
grep -q "Gateway auth mode: none" <<<"$status_output"
grep -q "Gateway auth source: not required" <<<"$status_output"
grep -q "Gateway models API enabled: false" <<<"$status_output"
grep -q "Gateway chat completions enabled: false" <<<"$status_output"
grep -q "Gateway responses enabled: false" <<<"$status_output"
grep -q "WebChat: http://127.0.0.1:19789/webchat" <<<"$status_output"
grep -q "WebChat default session: agent:default:main" <<<"$status_output"
grep -q "WebChat source: gateway-rest/webchat/internal" <<<"$status_output"
grep -q "Memory SQLite present: false" <<<"$status_output"
grep -q "Memory SQLite chunks: 0 (0 embedded)" <<<"$status_output"
grep -q "Pi-session safety active: false" <<<"$status_output"

node <<'NODE'
const { readFileSync, writeFileSync, mkdirSync } = require('node:fs');
const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(path, 'utf8'));
const piAgentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
mkdirSync(piAgentDir, { recursive: true });
config.routing = {
  ...(config.routing ?? {}),
  mode: 'pi-session',
  defaultAgentId: 'default',
  defaultModel: 'openai/gpt-5.1',
  pi: {
    agentDir: piAgentDir,
    resumeCap: { maxEntries: 321, dropErrorTurns: true },
    compaction: { reserveTokensFloor: 25000, safeguardFallback: true },
  },
};
writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
NODE

pi_output="$(./scripts/mindstone doctor)"
printf '%s\n' "$pi_output"
grep -q "piSession.isolation" <<<"$pi_output"
grep -q "piSession.resumeCap" <<<"$pi_output"
grep -q "321 entries" <<<"$pi_output"
grep -q "piSession.compactionFloor" <<<"$pi_output"
grep -q "25000" <<<"$pi_output"
grep -q "piSession.safeguardFallback" <<<"$pi_output"
grep -q "Result: ok" <<<"$pi_output"

pi_status_output="$(./scripts/mindstone status)"
printf '%s\n' "$pi_status_output"
grep -q "Pi-session safety active: true" <<<"$pi_status_output"
grep -q "Pi-session resume cap: true (321 entries, dropErrorTurns=true)" <<<"$pi_status_output"
grep -q "Pi-session compaction floor: 25000" <<<"$pi_status_output"
grep -q "Pi-session safeguard fallback: true" <<<"$pi_status_output"

# #242: in the Docker stack the agent dir is $HOME/.pi/agent because the image sets it there, on the
# stack's own volume. Inside a container, and only for the dir PI_CODING_AGENT_DIR names, that passes.
node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from "node:fs";
import { getMindStoneDoctorReport, getPiSessionSafetyStatus } from "./packages/mindstone-core/dist/index.js";
const fail = (m) => { console.error("FAIL: " + m); process.exit(1); };
const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const base = JSON.parse(readFileSync(path, "utf8"));
const home = "/home/node";
const imageDir = `${home}/.pi/agent`;
const run = (label, { agentDir, configured, inContainer }, want, note) => {
  const config = structuredClone(base);
  config.routing.pi = { ...config.routing.pi };
  if (agentDir === undefined) delete config.routing.pi.agentDir; else config.routing.pi.agentDir = agentDir;
  writeFileSync(path, JSON.stringify(config));
  const env = { ...process.env, HOME: home };
  if (configured === undefined) delete env.PI_CODING_AGENT_DIR; else env.PI_CODING_AGENT_DIR = configured;
  const check = getMindStoneDoctorReport({ env, inContainer }).checks.find((c) => c.id === "piSession.isolation");
  if (check?.severity !== want) fail(`${label}: piSession.isolation is ${check?.severity}, expected ${want} (${check?.detail})`);
  if (note && !String(check.detail).includes("inside this container")) fail(`${label}: the pass should say why: ${check.detail}`);
  console.log(`ok: isolation: ${label}: ${want}`);
};
run("Docker stack: the image's dir, in a container", { agentDir: undefined, configured: imageDir, inContainer: true }, "pass", true);
run("the image's dir with a trailing slash", { agentDir: undefined, configured: `${imageDir}/`, inContainer: true }, "pass", true);
run("same dir, not in a container", { agentDir: undefined, configured: imageDir, inContainer: false }, "fail");
run("in a container, config names the global dir but the image configures another", { agentDir: imageDir, configured: "/data/pi-agent", inContainer: true }, "fail");
run("in a container, nothing configured, the global dir from config", { agentDir: imageDir, configured: undefined, inContainer: true }, "fail");
run("an isolated dir", { agentDir: "/data/pi-agent", configured: imageDir, inContainer: false }, "pass");
run("the global dir with a trailing slash, not in a container", { agentDir: `${imageDir}/`, configured: undefined, inContainer: false }, "fail");
// The status the CLI and TUI show carries the same answer.
const s = getPiSessionSafetyStatus({ config: { routing: { mode: "pi-session" } }, piAgentDir: imageDir, piSessionDir: "/x", homeDir: home, configuredAgentDir: imageDir, inContainer: true });
// The Console's System Status page reads usesGlobalPiAgentDir: the container's own dir is isolated there too.
if (s.usesGlobalPiAgentDir || !s.globalDirIsContainersOwn) fail("status: the container's own dir should read as isolated: " + JSON.stringify(s));
const host = getPiSessionSafetyStatus({ config: { routing: { mode: "pi-session" } }, piAgentDir: imageDir, piSessionDir: "/x", homeDir: home, configuredAgentDir: imageDir, inContainer: false });
if (!host.usesGlobalPiAgentDir || host.globalDirIsContainersOwn) fail("status: the global dir outside a container should read as not isolated: " + JSON.stringify(host));
writeFileSync(path, JSON.stringify(base));
NODE

echo "doctor smoke passed"
