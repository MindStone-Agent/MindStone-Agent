#!/usr/bin/env bash
# Pi session ids (#521): a session file where a later entry reuses an earlier entry's id loads again, and a capped
# session never hands out an id that is still in its file. Pi's own SessionManager (the vendored build) and the
# gateway's resume cap, on files in a temporary folder; a load that would loop runs in a child process with a time and
# memory limit, so a failure is reported, not hung on. A gateway turn on a stuck conversation is checked too.
#   1. A stuck file (a later entry reusing an earlier id, as the resume cap's reuse leaves it) loads: the branch is the
#      chain the file meant, and the file on disk is unchanged.
#   2. A capped session, with the id source made to hand out a dropped id first, gives the new entry another id; the
#      file then loads.
#   3. A gateway turn on a conversation whose Pi session file is stuck is answered.
# Each check prints "FAIL <name>" when it fails. Binds gateway port base+134; the stub model picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-pi-session-ids.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 134))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Pi session ids smoke test (#521) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
export SESSIONS="${TEMP_RUNTIME}/pi-sessions"
mkdir -p "${SESSIONS}"

# A session file in the shape the resume cap's id reuse leaves: e1..e6, then a new entry that reuses e2's id with e6
# as its parent. Pi's full load lets the later entry win the id, so e3's parent becomes the new entry: a loop.
node --input-type=module - "${SESSIONS}/stuck.jsonl" <<'NODE'
import { writeFileSync } from "node:fs";
const file = process.argv[2];
const t = (i) => new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString();
const msg = (role, text, i) => role === "user"
  ? { role, content: [{ type: "text", text }], timestamp: Date.parse(t(i)) }
  : { role, content: [{ type: "text", text }], api: "openai-completions", provider: "stub", model: "stub-model", usage: { input: 10, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 12, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } }, stopReason: "stop", timestamp: Date.parse(t(i)) };
const lines = [{ type: "session", version: 3, id: "stuck-session", timestamp: t(0), cwd: "/tmp" }];
const ids = ["aaaa0001", "aaaa0002", "aaaa0003", "aaaa0004", "aaaa0005", "aaaa0006"];
ids.forEach((id, i) => lines.push({ type: "message", id, parentId: i === 0 ? null : ids[i - 1], timestamp: t(i + 1), message: msg(i % 2 === 0 ? "user" : "assistant", `TURN-${i + 1}`, i + 1) }));
lines.push({ type: "message", id: "aaaa0002", parentId: "aaaa0006", timestamp: t(7), message: msg("user", "TURN-7 reused id", 7) });
lines.push({ type: "message", id: "aaaa0008", parentId: "aaaa0002", timestamp: t(8), message: msg("assistant", "TURN-8", 8) });
writeFileSync(file, lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
NODE

# check <name> <script>: runs the script in a child with 20 s and 256 MB; FAIL on a non-zero exit or a timeout.
FAILED=0
check() {
  local name="$1" out
  if out="$(node --max-old-space-size=256 --input-type=module -e "$2" 2>&1 & pid=$!; ( sleep 20; kill -9 "${pid}" 2>/dev/null ) & watcher=$!; wait "${pid}"; status=$?; kill "${watcher}" 2>/dev/null; exit "${status}")"; then
    echo "ok ${name}"
  else
    echo "FAIL ${name}: ${out:0:400}"; FAILED=$((FAILED + 1))
  fi
}
export PROJECT_ROOT
COMMON='
import { pathToFileURL } from "node:url";
const root = process.env.PROJECT_ROOT;
const { SessionManager } = await import(pathToFileURL(`${root}/vendor/pi/packages/coding-agent/dist/core/session-manager.js`).href);
const gw = await import(pathToFileURL(`${root}/packages/mindstone-gateway/dist/index.js`).href);
const open = (file) => gw.openPiSessionManager ? gw.openPiSessionManager(() => SessionManager.open(file, process.env.SESSIONS)) : SessionManager.open(file, process.env.SESSIONS);
const fail = (m) => { console.error(m); process.exit(1); };
'

check "a stuck session file loads again" "${COMMON}
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
const file = process.env.SESSIONS + '/stuck.jsonl';
const before = createHash('sha256').update(readFileSync(file)).digest('hex');
const sm = open(file);
const branch = sm.getBranch();
const texts = branch.map((e) => e.message?.content?.[0]?.text);
if (JSON.stringify(texts) !== JSON.stringify(['TURN-1','TURN-2','TURN-3','TURN-4','TURN-5','TURN-6','TURN-7 reused id','TURN-8'])) fail('branch: ' + JSON.stringify(texts));
if (createHash('sha256').update(readFileSync(file)).digest('hex') !== before) fail('the session file was rewritten');
"

check "a capped session never hands out an id still in its file" "${COMMON}
import { readFileSync } from 'node:fs';
import { createRequire, syncBuiltinESMExports } from 'node:module';
const require = createRequire(import.meta.url);
const crypto = require('node:crypto');
const file = process.env.SESSIONS + '/capped.jsonl';
const t = Date.UTC(2026, 0, 1);
const user = (text, i) => ({ role: 'user', content: [{ type: 'text', text }], timestamp: t + i });
const reply = (text, i) => ({ role: 'assistant', content: [{ type: 'text', text }], api: 'openai-completions', provider: 'stub', model: 'stub-model', usage: { input: 10, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 12, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } }, stopReason: 'stop', timestamp: t + i });
const first = SessionManager.open(file, process.env.SESSIONS);
for (let i = 0; i < 20; i += 1) { first.appendMessage(user('TURN-' + i, 2 * i)); first.appendMessage(reply('ACK ' + i, 2 * i + 1)); }
const written = readFileSync(file, 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((e) => e.type === 'message');
if (written.length !== 40) fail('expected 40 messages written, got ' + written.length);
// The next load is capped to 6 entries: the first 34 ids are dropped but still in the file.
const sm = open(file);
const stats = gw.capPiSessionManagerOnLoad(sm, gw.resolvePiSessionResumeCapOptions({ maxEntries: 6 }));
if (stats.action !== 'capped') fail('the cap did not drop anything: ' + JSON.stringify(stats));
const dropped = written[0].id;
// The id source hands out the dropped id first, then random ones.
const original = crypto.randomUUID;
let calls = 0;
crypto.randomUUID = () => (calls++ === 0 ? dropped + '-0000-4000-8000-000000000000' : original());
syncBuiltinESMExports();
const id = sm.appendMessage(user('TURN-NEW', 100));
crypto.randomUUID = original;
syncBuiltinESMExports();
if (calls === 0) fail('the id source was not used (the test did not reach generateId)');
if (id === dropped) fail('the new entry reused the dropped id ' + dropped);
const again = SessionManager.open(file, process.env.SESSIONS);
const branch = again.getBranch();
if (branch.at(-1)?.message?.content?.[0]?.text !== 'TURN-NEW' || branch.length !== 41) fail('reloaded branch: ' + branch.length + ' entries, last ' + JSON.stringify(branch.at(-1)?.message?.content?.[0]?.text));
"

# 3. A gateway turn on a stuck conversation (the stub OpenAI server answers it).
node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_URL="http://127.0.0.1:$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")/v1"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { copyFileSync } from "node:fs";
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
import { piSessionFileForKey } from "./packages/mindstone-gateway/src/index.ts";
const result = upsertIsolatedProvider(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`, "stub", { name: "stub", baseUrl: process.env.STUB_URL!, api: "openai-completions", apiKey: "stub-synthetic-key", models: [{ id: "stub-model" }] });
if (!result.wrote) throw new Error(`registering the stub failed: ${result.error ?? "unknown"}`);
copyFileSync(`${process.env.SESSIONS}/stuck.jsonl`, piSessionFileForKey(process.env.SESSIONS!, "agent:console:console:smoke-owner:conv-stuck"));
TS
node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: "stub/stub-model" } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
env -i HOME="${HOME}" PATH="${PATH}" NODE_OPTIONS="--max-old-space-size=512" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="pi-session-ids-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
BASE="http://127.0.0.1:${GATEWAY_PORT}"
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
answer="$(curl -s -m 30 -X POST -H "Authorization: Bearer pi-session-ids-smoke-token" -H 'content-type: application/json' \
  -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: conv-stuck" \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"TURN-9 after the repair"}]}' "${BASE}/v1/chat/completions" || true)"
if [[ "${answer}" == *"STUB-OK local route verified"* ]]; then
  echo "ok a gateway turn on a stuck conversation is answered"
else
  echo "FAIL a gateway turn on a stuck conversation is answered: ${answer:0:300} $(tail -3 "${TEMP_RUNTIME}/gateway.log" | tr '\n' ' ' | cut -c1-300)"; FAILED=$((FAILED + 1))
fi
if grep -q "repaired the session tree in memory" "${TEMP_RUNTIME}/gateway.log"; then
  echo "ok the gateway log says the session was repaired"
else
  echo "FAIL the gateway log says the session was repaired: no line"; FAILED=$((FAILED + 1))
fi

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed"; exit 1; fi
echo "Pi session ids smoke test passed."
