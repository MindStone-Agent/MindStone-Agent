#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-auto-compact-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 8))"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"

cd "${PROJECT_ROOT}"

echo "== Auto-compact runtime policy smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh

python3 - <<'PY'
import json, os, pathlib
config_path = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
config = json.loads(config_path.read_text())
config["routing"] = {"mode": "mock", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "auto-compact-smoke"}}
config["agents"]["default"]["contextWindowTokens"] = 400
config["contextManagement"] = {
  "mode": "auto_compact",
  "checkpointWarningPercent": 20,
  "compactTargetPercent": 30,
  "keepRecentTokens": 120,
  "emergencyAutoHandoff": True,
}
config_path.write_text(json.dumps(config, indent=2) + "\n")
print(config_path)
PY

./scripts/start-gateway.sh >/tmp/mindstone-agent-auto-compact-gateway.log 2>&1 &
gateway_pid=$!
sleep 1

node <<'NODE'
const fs = await import("node:fs");
const path = await import("node:path");
const base = `http://127.0.0.1:${process.env.MINDSTONE_AGENT_GATEWAY_PORT}`;
const text = "Auto compact smoke payload. ".repeat(120);

async function request(path, init, expectedStatus) {
  const response = await fetch(`${base}${path}`, init);
  const body = await response.json();
  console.log(`${path} -> ${response.status}`);
  console.log(JSON.stringify(body, null, 2));
  if (response.status !== expectedStatus) process.exit(1);
  return body;
}

const send = await request(
  "/chat/send",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ text }),
  },
  200,
);
if (!send.ok || send.provider !== "mock") process.exit(1);
if (send.handoffReplay) process.exit(1);
if (send.promptWindow.mode !== "auto_compact") process.exit(1);
if (!send.promptWindow.autoCompact || send.promptWindow.autoCompact.event !== "auto_compact_required") process.exit(1);
if (send.promptWindow.autoCompact.action !== "request_compaction") process.exit(1);
if (send.promptWindow.autoCompact.reserveTokens <= 0) process.exit(1);

let history = await request("/chat/history", undefined, 200);
const compactEvent = history.entries.find((entry) => entry.metadata?.event === "auto_compact_required");
if (!compactEvent) process.exit(1);
if (compactEvent.metadata?.compactTargetPercent !== 30) process.exit(1);
if (compactEvent.metadata?.keepRecentTokens !== 120) process.exit(1);
if (compactEvent.metadata?.handoff?.written !== true) process.exit(1);
if (compactEvent.metadata?.compaction?.requested !== false) process.exit(1);
if (compactEvent.metadata?.compaction?.available !== false) process.exit(1);
if (compactEvent.metadata?.compaction?.substrate !== "none") process.exit(1);
if (compactEvent.metadata?.compaction?.reason !== "substrate_compaction_not_available_for_routing_mode") process.exit(1);
const latest = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "transcripts", ".handoff.md");
if (!fs.existsSync(latest)) process.exit(1);
// The history routes name no path on the host: not the handoff file's, not the checkpoint log's.
// The runtime dir is looked for by its last segment (the resolved path need not be spelled like the
// variable). Controls: the transcript on disk keeps the paths, so the entry had them to leave out.
const runtimeName = path.basename(process.env.MINDSTONE_AGENT_RUNTIME_DIR);
const transcriptDir = path.dirname(latest);
const stored = () => fs.readdirSync(transcriptDir).filter((name) => name.endsWith(".jsonl"))
  .flatMap((name) => fs.readFileSync(path.join(transcriptDir, name), "utf-8").split("\n").filter(Boolean).map((line) => JSON.parse(line)));
const fail = (message) => { console.error(message); process.exit(1); };
const noHostPath = (label, value) => {
  const text = JSON.stringify(value);
  if (text.includes(runtimeName) || text.includes("/.handoff.md")) fail(`${label} names a path on the host: ${text.slice(0, 600)}`);
};
const storedCompact = stored().find((entry) => entry.metadata?.event === "auto_compact_required");
if (!runtimeName.startsWith("mindstone-agent-auto-compact-smoke.")) fail(`control: unexpected runtime dir name ${runtimeName}`);
if (storedCompact?.metadata?.handoff?.path !== latest || storedCompact.metadata.handoff.latestPath !== latest || !storedCompact.metadata.handoff.logPath?.includes(runtimeName)
  || storedCompact.metadata.compaction?.details?.handoffPath !== latest || !storedCompact.text?.includes(latest)) {
  fail(`control: the stored auto-compact event should hold the handoff's path in its metadata and text: ${JSON.stringify(storedCompact)}`);
}
if (storedCompact.id !== compactEvent.id) fail("control: the history entry is not the stored auto-compact event");
for (const key of ["path", "latestPath", "logPath"]) if (key in compactEvent.metadata.handoff) fail(`GET /chat/history: the auto-compact event carries handoff.${key}`);
if ("handoffPath" in (compactEvent.metadata.compaction.details ?? {})) fail("GET /chat/history: the auto-compact event carries compaction.details.handoffPath");
if (compactEvent.metadata.handoff.entryCount !== storedCompact.metadata.handoff.entryCount || compactEvent.metadata.handoff.recentEntryCount !== storedCompact.metadata.handoff.recentEntryCount) fail("the auto-compact event lost its handoff counts");
if (compactEvent.metadata.compaction.details?.routingMode !== "mock") fail("the auto-compact event lost its compaction details");
if (!compactEvent.text?.includes("Emergency auto-handoff written to .handoff.md.")) fail(`the auto-compact event's text should name the handoff file only: ${compactEvent.text}`);
noHostPath("GET /chat/history", history);
if (!fs.readFileSync(latest, "utf-8").includes("MindStone-Agent Auto-Compact Handoff")) process.exit(1);

const status = await request("/status", undefined, 200);
if (!status.handoff?.exists) process.exit(1);
// GET /status carries no host path: the handoff is matched by its digest.
if ("path" in status.handoff) process.exit(1);
const { createHash } = await import("node:crypto");
if (status.handoff.sha256 !== createHash("sha256").update(fs.readFileSync(latest, "utf-8")).digest("hex")) process.exit(1);
if (!status.handoff.sha256 || status.handoff.bytes <= 0) process.exit(1);

const replay = await request(
  "/chat/send",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ text: "resume after handoff" }),
  },
  200,
);
if (!replay.ok || replay.provider !== "mock") process.exit(1);
if (!replay.handoffReplay) process.exit(1);
if (replay.handoffReplay.sha256 !== status.handoff.sha256) process.exit(1);
// The reply says which handoff was replayed by its digest, size and time, and not where the file is.
if (!(replay.handoffReplay.tokenEstimate > 0) || !replay.handoffReplay.updatedAt) fail(`the reply's handoffReplay lost its fields: ${JSON.stringify(replay.handoffReplay)}`);
if ("path" in replay.handoffReplay) fail(`POST /chat/send: handoffReplay carries the file's path: ${JSON.stringify(replay.handoffReplay)}`);
noHostPath("POST /chat/send", replay);

history = await request("/chat/history", undefined, 200);
const replayEvent = history.entries.find((entry) => entry.metadata?.event === "handoff_replayed");
if (!replayEvent) process.exit(1);
if (replayEvent.metadata?.durable !== false) process.exit(1);
if (replayEvent.metadata?.handoff?.sha256 !== status.handoff.sha256) process.exit(1);
const maintenanceEvent = history.entries.find((entry) => entry.metadata?.event === "post_compact_maintenance");
if (!maintenanceEvent) process.exit(1);
if (maintenanceEvent.metadata?.archive !== "pending") process.exit(1);
if (maintenanceEvent.metadata?.backfill !== "skipped") process.exit(1);
if (maintenanceEvent.metadata?.dreamCycle !== "pending_policy") process.exit(1);
if (maintenanceEvent.metadata?.durableMemoryWritten !== false) process.exit(1);
if (maintenanceEvent.metadata?.trigger !== "handoff_replayed") process.exit(1);
if (maintenanceEvent.metadata?.handoff?.sha256 !== status.handoff.sha256) process.exit(1);
// Controls: on disk the replay event and the maintenance event hold the handoff's path.
const storedReplay = stored().find((entry) => entry.id === replayEvent.id);
const storedMaintenance = stored().find((entry) => entry.id === maintenanceEvent.id);
if (storedReplay?.metadata?.handoff?.path !== latest || storedReplay.text !== `Replayed current handoff into prompt context from ${latest}.`) fail(`control: the stored replay event should hold the handoff's path: ${JSON.stringify(storedReplay)}`);
if (storedMaintenance?.metadata?.handoff?.path !== latest) fail(`control: the stored maintenance event should hold the handoff's path: ${JSON.stringify(storedMaintenance)}`);
if ("path" in replayEvent.metadata.handoff || "path" in maintenanceEvent.metadata.handoff) fail("GET /chat/history: a replay event carries handoff.path");
if (replayEvent.text !== "Replayed current handoff into prompt context from .handoff.md.") fail(`the replay event's text should name the handoff file only: ${replayEvent.text}`);
if (!(replayEvent.metadata.handoff.tokenEstimate > 0)) fail("the replay event lost its handoff fields");
noHostPath("GET /chat/history after the replay", history);
// The same entries over RPC.
const rpcHistory = await request("/rpc", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: "h1", method: "chat.history", params: {} }) }, 200);
if (rpcHistory.result?.entries?.length !== history.entries.length || !rpcHistory.result.entries.some((entry) => entry.id === replayEvent.id) || !rpcHistory.result.entries.some((entry) => entry.id === compactEvent.id)) fail("control: chat.history should return the same entries");
noHostPath("chat.history", rpcHistory);
NODE

echo "Auto-compact runtime policy smoke test passed."
