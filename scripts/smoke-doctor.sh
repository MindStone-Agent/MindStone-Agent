#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cd "$ROOT"
export MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/runtime"
./scripts/init-runtime.sh >/tmp/mindstone-agent-doctor-init.log

# A fresh install has no model set up (#561): the doctor fails it, with the fix.
output="$(./scripts/mindstone doctor || true)"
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
grep -q "No model configured" <<<"$output"
grep -q "Result: failed" <<<"$output"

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

# #507: routing.pi.compaction.enabled false turns Pi's threshold compaction off; the doctor warns and says what is left.
grep -q "piSession.thresholdCompaction" <<<"$pi_output" || { echo "the doctor should report Pi's threshold compaction"; exit 1; }
set_compaction() {
  ENABLED="$1" MODE="$2" node -e '
const fs = require("fs"); const p = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.routing.pi.compaction = { ...c.routing.pi.compaction, enabled: process.env.ENABLED === "false" ? false : undefined };
if (process.env.MODE) c.contextManagement = { mode: process.env.MODE }; else delete c.contextManagement;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
}
set_compaction false ""
off_output="$(./scripts/mindstone doctor || true)"
grep -E "piSession.thresholdCompaction" <<<"$off_output" | grep -qi "warn" || { echo "enabled: false should be a doctor warning"; grep piSession.thresholdCompaction <<<"$off_output"; exit 1; }
grep -q "long conversations rely on the sliding window and one overflow retry" <<<"$off_output" || { echo "the warning should say what is left in sliding_window mode"; exit 1; }
set_compaction false auto_compact
off_auto_output="$(./scripts/mindstone doctor || true)"
grep -q "every long conversation reaches the model's limit and relies on one overflow retry" <<<"$off_auto_output" || { echo "the warning should say what is left in auto_compact mode"; exit 1; }
# With routing.pi.noExtensions, enabled: false has no effect: the doctor says so and doesn't warn that it is off.
node -e '
const fs = require("fs"); const p = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.routing.pi.compaction = { ...c.routing.pi.compaction, enabled: false }; c.routing.pi.noExtensions = true; delete c.contextManagement;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
noext_output="$(./scripts/mindstone doctor || true)"
grep -E "piSession.thresholdCompaction:" <<<"$noext_output" | grep -q "\[pass\]" || { echo "with noExtensions, threshold compaction is on: no warning"; grep piSession.thresholdCompaction <<<"$noext_output"; exit 1; }
grep -E "piSession.thresholdCompactionIgnored" <<<"$noext_output" | grep -q "\[info\]" || { echo "with noExtensions, the doctor should say enabled: false has no effect"; exit 1; }
node -e '
const fs = require("fs"); const p = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const c = JSON.parse(fs.readFileSync(p, "utf8")); delete c.routing.pi.noExtensions;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
set_compaction "" ""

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
  if (note && !String(check.detail).includes("in a container: this is the image's own agent directory")) fail(`${label}: the pass should say why: ${check.detail}`);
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

# Agent descriptions (#452): a description in config.json that breaks the Console's rule (one line of plain text, at
# most 160 characters), written by hand, is a warning that names the agent and says how to fix it; a good one passes;
# with none set there is no check at all.
MINDSTONE_AGENT_ROOT="$(pwd)" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { getMindStoneDoctorReport } from "./packages/mindstone-core/src/index.ts";
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR!}/mindstone/config.json`;
const original = readFileSync(configPath, "utf8");
const withDescription = (description: unknown) => {
  const config = JSON.parse(original);
  config.agents ??= {};
  config.agents.default = { ...config.agents.default };
  if (description === undefined) delete config.agents.default.description;
  else config.agents.default.description = description;
  writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
  return getMindStoneDoctorReport({ env: process.env }).checks.filter((entry) => entry.id === "agents.description");
};
try {
  const long = withDescription("d".repeat(195));
  assert.equal(long.length, 1, "one agents.description check");
  assert.equal(long[0]!.severity, "warn", `a 195-character description warns: ${JSON.stringify(long)}`);
  assert.match(long[0]!.detail ?? "", /agents\.default\.description is 195 characters: one line of plain text, at most 160 characters/);
  assert.match(long[0]!.detail ?? "", /Edit it in config\.json, or in MindStone settings > Agent descriptions/, "the warning says where to fix it");
  const twoLines = withDescription("line one\nline two");
  assert.equal(twoLines[0]?.severity, "warn", "a two-line description warns");
  assert.match(twoLines[0]?.detail ?? "", /has a line break/);
  const good = withDescription("d".repeat(160));
  assert.equal(good[0]?.severity, "pass", `a 160-character description passes: ${JSON.stringify(good)}`);
  assert.equal(withDescription(undefined).length, 0, "no description set: no check");
  assert.equal(withDescription("").length, 1, "an empty description counts as set");
  assert.equal(withDescription("")[0]?.severity, "pass", "an empty description passes (it means none)");
  console.log("doctor agent description checks passed");
} finally {
  writeFileSync(configPath, original);
}
TS

# The decision model (#317 phase 2), against the stub Ollama decision routes (scripts/stub-systemone.mjs; no
# model is run): the tev1 suggestion with none set, a decision model that answers on /v1/systemone and is "not
# calibrated", a chat model refused with the fix, and a non-Ollama provider refused by config.
node scripts/stub-systemone.mjs >"$TMP_DIR/systemone.json" &
systemone_pid=$!
trap 'kill "$systemone_pid" >/dev/null 2>&1 || true; rm -rf "$TMP_DIR"' EXIT
for _ in $(seq 1 50); do [[ -s "$TMP_DIR/systemone.json" ]] && break; sleep 0.1; done
export SYSTEMONE_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$TMP_DIR/systemone.json")"
set_decision() {
  DECISION="$1" node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from "node:fs";
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
upsertIsolatedProvider(`${runtime}/pi-agent`, "ollama", { name: "Ollama (local)", baseUrl: `http://127.0.0.1:${process.env.SYSTEMONE_PORT}/v1`, api: "openai-completions", apiKey: "ollama" });
upsertIsolatedProvider(`${runtime}/pi-agent`, "lmstudio", { name: "LM Studio (local)", baseUrl: `http://127.0.0.1:${process.env.SYSTEMONE_PORT}/v1`, api: "openai-completions", apiKey: "lm-studio" });
const path = `${runtime}/mindstone/config.json`;
const config = JSON.parse(readFileSync(path, "utf8"));
if (process.env.DECISION) config.routing.backgroundDecisionModel = process.env.DECISION; else delete config.routing.backgroundDecisionModel;
config.memory = { ...(config.memory ?? {}), implicitLearning: { enabled: process.env.IMPLICIT !== "off" } };
writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
NODE
}
learning_line() { (./scripts/mindstone doctor || true) | tr '\n' ' ' | grep -oE "memory\.learning.{0,250}.{0,250}.{0,250}"; }
set_decision ""
line="$(learning_line)"; printf '%s\n' "$line"
grep -q "Learning from conversations is off" <<<"$line"
grep -q "ollama/tev1:latest (a decision model, not calibrated) is on your Ollama" <<<"$line"
# Implicit learning off (the default): doctor says so, whatever the decision model.
IMPLICIT=off set_decision "ollama/tev1:latest"
line="$(learning_line)"; printf '%s\n' "$line"
grep -q "Learning from conversations is off" <<<"$line"
grep -q "implicit learning off (opt-in; unmeasured)" <<<"$line"
grep -q "learning needs both memory.implicitLearning.enabled true" <<<"$line"
# A configured decision model that would be refused is still shown, as information, with implicit learning off.
IMPLICIT=off set_decision "lmstudio/qwen3:4b"
line="$(learning_line)"; printf '%s\n' "$line"
grep -q "Learning from conversations is off" <<<"$line"
grep -q "the configured decision model lmstudio/qwen3:4b would be refused" <<<"$line"
set_decision "ollama/tev1:latest"
line="$(learning_line)"; printf '%s\n' "$line"
grep -Eq "decision model ollama/tev1:latest answers on /v1/systemone \([0-9]+ ms\), not calibrated" <<<"$line"
set_decision "ollama/llama3.2:3b"
line="$(learning_line)"; printf '%s\n' "$line"
grep -q "decision model ollama/llama3.2:3b is refused (not calibrated): llama3.2:3b is a chat model" <<<"$line"
grep -q "Fix: " <<<"$line"
set_decision "lmstudio/qwen3:4b"
line="$(learning_line)"; printf '%s\n' "$line"
grep -q "the decision model is refused" <<<"$line"
grep -q "isn't an Ollama provider" <<<"$line"
grep -q "Fix: set routing.backgroundDecisionModel to a decision model on a local Ollama provider, for example ollama/tev1:latest" <<<"$line"
set_decision ""

# The project folder (#613): the doctor asks the sandbox (POST /v1/project, a stand-in here) and compares it with what
# the installer set (MINDSTONE_PROJECT_DIR). D1 mounted as the installer mounts it; D2 set but not mounted (a stack
# started without compose.project.yml); D3 mounted with a problem (.git writable); D4 mounted but unknown to the
# gateway; D5 no folder; D9 and D10 hook managers in .git/hooks.
SANDBOX_STUB_PORT="$(( ${MINDSTONE_SMOKE_PORT_BASE:-19800} + 92 ))"
PROJECT_STATE="$TMP_DIR/project-state.json"
printf '%s\n' "$(openssl rand -hex 32)" >"$TMP_DIR/sandbox-token"
SANDBOX_TOKEN="$(cat "$TMP_DIR/sandbox-token")" PROJECT_STATE="$PROJECT_STATE" PORT="$SANDBOX_STUB_PORT" node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  if (req.method !== "POST" || req.url !== "/v1/project" || req.headers.authorization !== `Bearer ${process.env.SANDBOX_TOKEN}`) { res.writeHead(401); return res.end("{}"); }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(fs.readFileSync(process.env.PROJECT_STATE, "utf8"));
}).listen(Number(process.env.PORT), "127.0.0.1");
' &
sandbox_stub=$!
# Both stand-ins go with the smoke, the decision model's included (its trap is replaced here).
trap 'kill "$sandbox_stub" "$systemone_pid" >/dev/null 2>&1 || true; rm -rf "$TMP_DIR"' EXIT
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$SANDBOX_STUB_PORT") 2>/dev/null && break; sleep 0.1; done
# The doctor's project lines, as `mindstone doctor` builds and prints them (getMindStoneDoctorReport, the sandbox asked
# with sandboxProjectDoctorResult), but asking the stand-in sandbox with plain fetch: the CLI's own fetch keeps to the
# stack network and refuses a loopback sandbox when this smoke runs in a container (/.dockerenv), as a CI runner may.
# The doctor's code is the product's; only the transport to the stand-in is the test's. D7 runs the CLI itself.
cat >"$TMP_DIR/project-doctor.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const core = await import(pathToFileURL(`${process.cwd()}/packages/mindstone-core/dist/index.js`).href);
const sandboxProjectResult = await core.sandboxProjectDoctorResult(process.env, { fetchImpl: fetch });
const report = core.getMindStoneDoctorReport({ ...(sandboxProjectResult ? { sandboxProjectResult } : {}) });
for (const check of report.checks) {
  process.stdout.write(`[${check.severity}] ${check.id}: ${check.title}${check.detail ? `\n    ${check.detail}` : ""}\n`);
}
JS
project_doctor() { MINDSTONE_SANDBOX_TOKEN_FILE="$TMP_DIR/sandbox-token" MINDSTONE_SANDBOX_URL="http://127.0.0.1:$SANDBOX_STUB_PORT" "$@" node "$TMP_DIR/project-doctor.mjs" 2>&1 | grep -E -A1 "sandbox\.project" || true; }
# dcheck NAME PATTERN: the doctor's project lines hold PATTERN (a grep -E pattern), or the smoke stops naming NAME.
dcheck() { if grep -Eq -- "$2" <<<"$line"; then echo "ok: $1"; else echo "FAIL: $1"; exit 1; fi; }
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":true,"uid":1500,"gid":1500}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D1) mounted as the installer mounts it: a pass naming the folder, .git read-only and the ids" '\[pass\] sandbox\.project: Project folder /home/dev/game is mounted read-write at /workspace/project; \.git is read-only; the sandbox runs as 1500:1500'
dcheck "(D1) mounted, but the sandbox is off: a warning" "\\[warn\\] sandbox\\.project\\.tools: .*shell tools don't run in the sandbox \\(sandbox\\.enabled is off\\)"
# The folder mounted against the one approved (its device and inode, recorded by the installer), on native Linux.
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":true,"uid":1500,"gid":1500,"dev":"2049","ino":"131074"}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game MINDSTONE_PROJECT_ID=native-linux:2049:131074)"; printf '%s\n' "$line"
dcheck "(D8) the folder approved is the one mounted: a pass" '\[pass\] sandbox\.project: Project folder /home/dev/game is mounted'
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game MINDSTONE_PROJECT_ID=native-linux:2049:999)"; printf '%s\n' "$line"
dcheck "(D8) another folder at the approved path: a fail saying it changed since it was approved" '\[fail\] sandbox\.project: .*The project folder changed since it was approved'
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game MINDSTONE_PROJECT_ID=vm:2049:999)"; printf '%s\n' "$line"
dcheck "(D8) on a VM-backed engine the numbers aren't compared" '\[pass\] sandbox\.project: Project folder /home/dev/game is mounted'
# Hook managers in the folder's .git/hooks, as the sandbox names them: a warning each, the folder still passing; and a
# warning when the sandbox can't read .git/hooks.
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":true,"uid":1500,"gid":1500,"hookManagers":[{"manager":"pre-commit","hooks":["pre-commit"],"file":".pre-commit-config.yaml","notice":"git commit in this folder runs the commands listed in .pre-commit-config.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"}]}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D9) a hook manager in .git/hooks: a warning naming it and the file it runs commands from" '\[warn\] sandbox\.project\.hooks: Git commit in this folder runs the commands listed in \.pre-commit-config\.yaml, which the agent can edit \(pre-commit, from \.git/hooks: pre-commit\)'
dcheck "(D9) the folder still passes" '\[pass\] sandbox\.project: Project folder /home/dev/game is mounted'
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":true,"uid":1500,"gid":1500,"hookManagers":null}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D10) .git/hooks the sandbox can't read: a warning that it can't be checked" "\\[warn\\] sandbox\\.project\\.hooks: Whether a git hook in the project folder's \\.git/hooks runs commands from files the agent can edit can't be checked"
printf '{"project":null,"mounted":false,"gitReadOnly":false,"uid":1000,"gid":1000}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D2) set but not mounted: a fail saying the stack was started without the installer's files" "\\[fail\\] sandbox\\.project: .*A project folder is set \\(/home/dev/game\\) but the sandbox doesn't have it mounted: the stack was started without the installer's files"
dcheck "(D2) and how to start it with the project files, the caseless one included" 'compose\.project\.yml \[-f compose\.project-caseless\.yml\] up -d'
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":false,"uid":1500,"gid":1500,"problem":"/workspace/project/.git is mounted read-write"}' >"$PROJECT_STATE"
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D3) mounted with a problem: a fail naming it" "\\[fail\\] sandbox\\.project: .*isn't mounted as the installer mounts it"
dcheck "(D3) the problem is named" '\.git is mounted read-write'
if grep -q "\[pass\] sandbox.project" <<<"$line"; then echo "FAIL: (D3) not a pass"; exit 1; fi
printf '{"project":"/workspace/project","mounted":true,"gitReadOnly":true,"uid":1500,"gid":1500}' >"$PROJECT_STATE"
line="$(project_doctor env -u MINDSTONE_PROJECT_DIR)"; printf '%s\n' "$line"
dcheck "(D4) mounted but unknown to the gateway: a warning" "\\[warn\\] sandbox\\.project: The sandbox has a project folder mounted that the gateway doesn't know about"
printf '{"project":null,"mounted":false,"gitReadOnly":false,"uid":1000,"gid":1000}' >"$PROJECT_STATE"
line="$(project_doctor env -u MINDSTONE_PROJECT_DIR)"; printf '%s\n' "$line"
dcheck "(D5) no folder: says how to set one" '\[info\] sandbox\.project: No project folder \(install-stack\.sh --project <path> sets one\)'
kill "$sandbox_stub" 2>/dev/null || true
line="$(project_doctor env MINDSTONE_PROJECT_DIR=/home/dev/game)"; printf '%s\n' "$line"
dcheck "(D6) a sandbox that doesn't answer: a warning, not a pass" "\\[warn\\] sandbox\\.project: A project folder is set \\(/home/dev/game\\), but whether the sandbox has it mounted can't be checked"
# Without a sandbox (a native install) there is no project line at all.
line="$(MINDSTONE_PROJECT_DIR=/home/dev/game ./scripts/mindstone doctor 2>&1 | grep -E "sandbox\.project" || true)"
if [[ -n "$line" ]]; then echo "FAIL: (D7) a native install has no project line"; exit 1; fi
echo "ok: (D7) a native install has no project line"

# Godot in the sandbox (#656): the doctor runs the image's /usr/local/bin/godot --version in the sandbox (POST /v1/exec,
# a stand-in here, which records what it was asked) and reports one of three states. DG1 a version; DG2 none (the
# command's sentinel, exit 127); DG3 a refusal (ENOPROJECT), DG4 the command timing out in the sandbox, DG5 a sandbox that
# doesn't answer in time, DG8 a stream error line, DG9 another exit, DG10 a stream with no final line, DG11 exit 127 with
# bash's "command not found", DG12 a broken link, DG13 exit 0 with no version, DG14 a line that isn't JSON, and DG6 a
# sandbox that is down: each "couldn't be checked", not "no Godot"; DG7 a native install has no Godot line.
GODOT_STUB_PORT="$(( ${MINDSTONE_SMOKE_PORT_BASE:-19800} + 148 ))"
GODOT_STATE="$TMP_DIR/godot-state"; GODOT_ASKED="$TMP_DIR/godot-asked.json"
SANDBOX_TOKEN="$(cat "$TMP_DIR/sandbox-token")" GODOT_STATE="$GODOT_STATE" GODOT_ASKED="$GODOT_ASKED" PORT="$GODOT_STUB_PORT" node -e '
const fs = require("fs");
const b64 = (s) => Buffer.from(s).toString("base64");
require("http").createServer((req, res) => {
  let body = "";
  req.on("data", (d) => { body += d; });
  req.on("end", () => {
    if (req.method !== "POST" || req.url !== "/v1/exec" || req.headers.authorization !== `Bearer ${process.env.SANDBOX_TOKEN}`) { res.writeHead(401); return res.end("{}"); }
    fs.writeFileSync(process.env.GODOT_ASKED, body);
    const state = fs.readFileSync(process.env.GODOT_STATE, "utf8").trim();
    if (state === "refused") { res.writeHead(503, { "content-type": "application/json" }); return res.end(JSON.stringify({ error: "sandbox: the project folder is not mounted as expected", code: "ENOPROJECT" })); }
    if (state === "hang") { res.writeHead(200, { "content-type": "application/x-ndjson" }); res.flushHeaders(); return; }
    res.writeHead(200, { "content-type": "application/x-ndjson" });
    if (state === "garbage") return res.end("not json\n");
    const lines = [{ k: 1 }];
    if (state === "version") lines.push({ o: b64("4.8.stable.official.6b1d9928d\n") }, { exit: 0 });
    if (state === "none") lines.push({ o: b64("MINDSTONE_NO_GODOT\n") }, { exit: 127 });
    if (state === "timeout") lines.push({ timeout: 10 });
    if (state === "spawnerror") lines.push({ error: "could not start the command: spawn /bin/bash EACCES" });
    if (state === "exit2") lines.push({ o: b64("x\n") }, { exit: 2 });
    if (state === "truncated") lines.push({ o: b64("4.8.stable.official.6b1d9928d\n") });
    if (state === "oldtext") lines.push({ o: b64("bash: line 1: godot: command not found\n") }, { exit: 127 });
    if (state === "brokenlink") lines.push({ o: b64("bash: line 1: /usr/local/bin/godot: No such file or directory\n") }, { exit: 127 });
    if (state === "noversion") lines.push({ o: b64("hello\n") }, { exit: 0 });
    res.end(lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
  });
}).listen(Number(process.env.PORT), "127.0.0.1");
' &
godot_stub=$!
trap 'kill "$godot_stub" "$sandbox_stub" "$systemone_pid" >/dev/null 2>&1 || true; rm -rf "$TMP_DIR"' EXIT
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$GODOT_STUB_PORT") 2>/dev/null && break; sleep 0.1; done
# The doctor's Godot line as `mindstone doctor` builds it (sandboxGodotDoctorResult, then getMindStoneDoctorReport), asking
# the stand-in with plain fetch, as for the project lines above. GODOT_TIMEOUT_MS shortens the wait for DG5 only.
cat >"$TMP_DIR/godot-doctor.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const core = await import(pathToFileURL(`${process.cwd()}/packages/mindstone-core/dist/index.js`).href);
const timeout = process.env.GODOT_TIMEOUT_MS ? { timeoutMs: Number(process.env.GODOT_TIMEOUT_MS) } : {};
const sandboxGodotResult = await core.sandboxGodotDoctorResult(process.env, { fetchImpl: fetch, ...timeout });
const report = core.getMindStoneDoctorReport({ ...(sandboxGodotResult ? { sandboxGodotResult } : {}) });
for (const check of report.checks) {
  process.stdout.write(`[${check.severity}] ${check.id}: ${check.title}${check.detail ? `\n    ${check.detail}` : ""}\n`);
}
JS
godot_doctor() { MINDSTONE_SANDBOX_TOKEN_FILE="$TMP_DIR/sandbox-token" MINDSTONE_SANDBOX_URL="http://127.0.0.1:$GODOT_STUB_PORT" "$@" node "$TMP_DIR/godot-doctor.mjs" 2>&1 | grep -E -A1 "sandbox\.godot" || true; }
not_none() { if grep -q "No Godot in the sandbox image" <<<"$line"; then echo "FAIL: $1"; exit 1; fi; echo "ok: $1"; }
echo version >"$GODOT_STATE"
line="$(godot_doctor env)"; printf '%s\n' "$line"
dcheck "(DG1) the sandbox has Godot: its version" '\[info\] sandbox\.godot: Godot in the sandbox: 4\.8\.stable\.official\.6b1d9928d'
asked="$(node -e 'const b = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log([b.command, b.cwd, b.timeoutSeconds].join("|"))' "$GODOT_ASKED" 2>&1 || true)"
GODOT_ASK='if [ -e /usr/local/bin/godot ] || [ -L /usr/local/bin/godot ]; then exec /usr/local/bin/godot --version; fi; echo MINDSTONE_NO_GODOT; exit 127'
if [[ "$asked" == "$GODOT_ASK|/tmp|10" ]]; then echo "ok: (DG1) asked with the fixed command, the image's /usr/local/bin/godot by its path (no PATH lookup), from /tmp, with its own 10 s timeout"; else echo "FAIL: (DG1) asked with the fixed command, the image's /usr/local/bin/godot by its path (no PATH lookup), from /tmp, with its own 10 s timeout ($asked)"; exit 1; fi
echo none >"$GODOT_STATE"
line="$(godot_doctor env)"; printf '%s\n' "$line"
dcheck "(DG2) the image has no Godot (the command's own sentinel, exit 127): no Godot, and how to add it" '\[info\] sandbox\.godot: No Godot in the sandbox image \(install-stack\.sh --with-godot adds it\)'
echo refused >"$GODOT_STATE"
line="$(godot_doctor env)"; printf '%s\n' "$line"
dcheck "(DG3) the sandbox refuses the command (ENOPROJECT): couldn't be checked, with the reason" "\\[warn\\] sandbox\\.godot: Whether the sandbox has Godot couldn't be checked \\(the sandbox refused godot --version \\(HTTP 503, ENOPROJECT\\)\\)"
not_none "(DG3) and it isn't reported as no Godot"
echo timeout >"$GODOT_STATE"
line="$(godot_doctor env)"; printf '%s\n' "$line"
dcheck "(DG4) the command times out in the sandbox: couldn't be checked, naming the timeout" "\\[warn\\] sandbox\\.godot: Whether the sandbox has Godot couldn't be checked \\(godot --version didn't finish within 10 s in the sandbox\\)"
not_none "(DG4) and it isn't reported as no Godot"
echo hang >"$GODOT_STATE"
line="$(godot_doctor env GODOT_TIMEOUT_MS=1500)"; printf '%s\n' "$line"
dcheck "(DG5) a sandbox that doesn't answer in time: couldn't be checked, naming the wait" "\\[warn\\] sandbox\\.godot: Whether the sandbox has Godot couldn't be checked \\(the sandbox didn't answer within 1\\.5 s\\)"
not_none "(DG5) and it isn't reported as no Godot"
# Every other way the answer can fall short (#656 S2-3), each a warning with its reason and not "no Godot".
couldnt() { # couldnt STATE NAME REASON: the stand-in answers STATE; the line is "couldn't be checked (REASON...)"
  echo "$1" >"$GODOT_STATE"
  line="$(godot_doctor env)"; printf '%s\n' "$line"
  dcheck "$2" "\\[warn\\] sandbox\\.godot: Whether the sandbox has Godot couldn't be checked \\($3"
  not_none "$2, and not no Godot"
}
couldnt spawnerror "(DG8) a stream error line (a command that couldn't start)" "the sandbox couldn't run godot --version \\(could not start the command"
couldnt exit2 "(DG9) another exit (2)" "godot --version exited 2 in the sandbox\\)"
couldnt truncated "(DG10) a stream with no final line" "the sandbox's answer ended before godot --version did\\)"
couldnt oldtext "(DG11) exit 127 with bash's \"command not found\" (not the sentinel)" "godot --version exited 127 in the sandbox\\)"
couldnt brokenlink "(DG12) a broken /usr/local/bin/godot link (exit 127, No such file or directory)" "godot --version exited 127 in the sandbox\\)"
couldnt noversion "(DG13) exit 0 with no version line" "godot --version printed no version this doctor reads\\)"
couldnt garbage "(DG14) a line that isn't JSON" "the sandbox's answer isn't one this doctor reads\\)"
kill "$godot_stub" 2>/dev/null || true; wait "$godot_stub" 2>/dev/null || true
line="$(godot_doctor env)"; printf '%s\n' "$line"
dcheck "(DG6) a sandbox that is down: couldn't be checked" "\\[warn\\] sandbox\\.godot: Whether the sandbox has Godot couldn't be checked \\(the sandbox can't be reached"
not_none "(DG6) and it isn't reported as no Godot"
line="$(./scripts/mindstone doctor 2>&1 | grep -E "sandbox\.godot" || true)"
if [[ -n "$line" ]]; then echo "FAIL: (DG7) a native install has no Godot line"; exit 1; fi
echo "ok: (DG7) a native install has no Godot line"

echo "doctor smoke passed"
