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

# The agent directory at $HOME/.pi/agent fails the isolation check on a host, and passes in the
# container image, where the image itself sets PI_CODING_AGENT_DIR to it (#242).
MINDSTONE_AGENT_ROOT="$(pwd)" npx tsx <<'TS'
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { getMindStoneDoctorReport } from "./packages/mindstone-core/src/index.ts";
const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR!;
const configPath = `${runtime}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
delete config.routing.pi.agentDir;
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
const home = `${runtime}/home`;
const globalDir = `${home}/.pi/agent`;
mkdirSync(globalDir, { recursive: true });
const marker = `${runtime}/dockerenv`;
writeFileSync(marker, "");
const isolation = (env: Record<string, string>, containerMarkerPath: string) => {
  const report = getMindStoneDoctorReport({ env: { ...process.env, HOME: home, ...env }, containerMarkerPath });
  const found = report.checks.filter((entry) => JSON.stringify(entry).includes('"piSession.isolation"'));
  assert.equal(found.length, 1, "one piSession.isolation check");
  return found[0];
};
const onHost = isolation({ PI_CODING_AGENT_DIR: globalDir }, `${runtime}/no-such-marker`);
assert.equal(onHost.severity, "fail", "on a host, $HOME/.pi/agent fails the isolation check");
const inImage = isolation({ PI_CODING_AGENT_DIR: globalDir }, marker);
assert.equal(inImage.severity, "pass", `in the image, its own agent directory passes: ${JSON.stringify(inImage)}`);
assert.match(JSON.stringify(inImage), /in a container: this is the image's own agent directory/, "the pass says why");
// In a container, but the directory was pointed at $HOME/.pi/agent by the config, not by the image: still a failure.
config.routing.pi.agentDir = globalDir;
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
const byConfig = isolation({ PI_CODING_AGENT_DIR: `${runtime}/pi-agent` }, marker);
assert.equal(byConfig.severity, "fail", "a config that points at $HOME/.pi/agent in a container still fails");
// Anywhere else passes as before, with no note.
config.routing.pi.agentDir = `${runtime}/pi-agent`;
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
const elsewhere = isolation({ PI_CODING_AGENT_DIR: `${runtime}/pi-agent` }, marker);
assert.equal(elsewhere.severity, "pass");
assert.doesNotMatch(JSON.stringify(elsewhere), /in a container/);
console.log("doctor isolation checks passed");
TS

echo "doctor smoke passed"
