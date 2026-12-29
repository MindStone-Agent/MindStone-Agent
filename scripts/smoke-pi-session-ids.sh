#!/usr/bin/env bash
# Pi session ids (#521): a session file where a later entry reuses an earlier entry's id loads again, and a capped
# session never hands out an id that is still in its file. Pi's own SessionManager (the vendored build) and the
# gateway's resume cap, on files in a temporary folder; a load that would loop runs in a child process with a time and
# memory limit, so a failure is reported, not hung on. Then the gateway, on conversations whose session file is stuck.
#   1. A stuck file (a later entry reusing an earlier id, as the resume cap's reuse leaves it) loads: the branch is the
#      chain the file meant, and the file on disk is unchanged.
#   2. A capped session, with the id source made to hand out a dropped id first, gives the new entry another id; the
#      file then loads.
#   3. A crafted file naming a renamed duplicate's new id before that entry (which would loop) loads too.
#   4. After a rewind to a renamed entry and two appended turns, the next load gives the same branch (the turns before
#      it, then the new ones): the renames are the same on every load, and the appended lines name the renamed id.
#   5. A label and a compaction that name a duplicated id resolve to the entry they meant.
#   6. One id repeated 20,000 times loads in under 2 seconds (the renaming is linear).
#   7. Every Pi session open in the packages goes through the repair (a source check: the rewind undo's reopen only
#      branches and appends, which don't walk the tree, so no gateway behaviour shows that one site).
#   8. Through the gateway: a turn on a stuck file is answered, and the log says the session was repaired without its
#      file name. On a conversation the gateway wrote, then made stuck the way the resume cap's reuse did (a later
#      turn's entry given an earlier reply's id): while its newest entries still lead back through the reused id, a
#      reply stopped part way (kept through a reopen) and the gateway's own compaction (an emergency handoff); then a
#      regenerate to the renamed entry, the next turn, and a regenerate the client leaves (put back through a reopen).
#      Each works, and the model is sent the conversation the client holds.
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

check "a crafted file naming a renamed duplicate's id before that entry loads" "${COMMON}
import { writeFileSync } from 'node:fs';
const file = process.env.SESSIONS + '/crafted.jsonl';
const t = (i) => new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString();
const m = (id, parentId, text, i) => ({ type: 'message', id, parentId, timestamp: t(i), message: { role: 'user', content: [{ type: 'text', text }], timestamp: i } });
// e0 names x0000000~dup1, the name the first x0000000 gets in memory, whose parent is e0.
writeFileSync(file, [{ type: 'session', version: 3, id: 'crafted', timestamp: t(0), cwd: '/tmp' }, m('e0000000', 'x0000000~dup1', 'E0', 1), m('x0000000', 'e0000000', 'X1', 2), m('x0000000', 'x0000000', 'X2', 3)].map((l) => JSON.stringify(l)).join('\n') + '\n');
const sm = open(file);
for (const entry of sm.getEntries()) if (sm.getBranch(entry.id).length > 3) fail('a branch of ' + sm.getBranch(entry.id).length + ' entries');
"

check "renames are the same on every load, and a rewind to a renamed entry survives a reload" "${COMMON}
import { readFileSync, copyFileSync } from 'node:fs';
const file = process.env.SESSIONS + '/rewind.jsonl';
copyFileSync(process.env.SESSIONS + '/stuck.jsonl', file);
const t = Date.UTC(2026, 0, 2);
const user = (text, i) => ({ role: 'user', content: [{ type: 'text', text }], timestamp: t + i });
const reply = (text, i) => ({ role: 'assistant', content: [{ type: 'text', text }], api: 'openai-completions', provider: 'stub', model: 'stub-model', usage: { input: 10, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 12, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } }, stopReason: 'stop', timestamp: t + i });
const first = open(file);
const renamed = first.getEntries().find((e) => e.message?.content?.[0]?.text === 'TURN-2')?.id;
if (renamed !== 'aaaa0002~dup1') fail('the first duplicate is named ' + renamed);
first.branch(renamed);
first.appendMessage(user('TURN-3 regenerated', 1));
first.appendMessage(reply('TURN-4 regenerated', 2));
const tail = readFileSync(file, 'utf8').trim().split('\n').slice(-2).map((l) => JSON.parse(l));
if (tail[0].parentId !== 'aaaa0002~dup1') fail('the appended line names ' + tail[0].parentId + ', not the renamed id');
const again = open(file);
const texts = again.getBranch().map((e) => e.message?.content?.[0]?.text);
if (JSON.stringify(texts) !== JSON.stringify(['TURN-1', 'TURN-2', 'TURN-3 regenerated', 'TURN-4 regenerated'])) fail('reloaded branch: ' + JSON.stringify(texts));
"

check "a label and a compaction naming a duplicated id resolve to the entry they meant" "${COMMON}
import { writeFileSync } from 'node:fs';
const file = process.env.SESSIONS + '/refs.jsonl';
const t = (i) => new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString();
const usage = { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const u = (id, parentId, text, i) => ({ type: 'message', id, parentId, timestamp: t(i), message: { role: 'user', content: [{ type: 'text', text }], timestamp: i } });
const a = (id, parentId, text, i) => ({ type: 'message', id, parentId, timestamp: t(i), message: { role: 'assistant', content: [{ type: 'text', text }], api: 'openai-completions', provider: 'stub', model: 'stub-model', usage, stopReason: 'stop', timestamp: i } });
// c2000000 is A1, then reused by A2. The first label was written while c2000000 was A1; the second label and the
// compaction while it was A2.
writeFileSync(file, [
  { type: 'session', version: 3, id: 'refs', timestamp: t(0), cwd: '/tmp' },
  u('c1000000', null, 'U1', 1),
  a('c2000000', 'c1000000', 'A1', 2),
  { type: 'label', id: 'c3000000', parentId: 'c2000000', targetId: 'c2000000', label: 'first-A1', timestamp: t(3) },
  u('c4000000', 'c3000000', 'U2', 4),
  a('c2000000', 'c4000000', 'A2 reused', 5),
  { type: 'label', id: 'c6000000', parentId: 'c2000000', targetId: 'c2000000', label: 'second-A2', timestamp: t(6) },
  { type: 'compaction', id: 'c7000000', parentId: 'c6000000', summary: 'S', firstKeptEntryId: 'c2000000', tokensBefore: 10, timestamp: t(7) },
].map((l) => JSON.stringify(l)).join('\n') + '\n');
const sm = open(file);
const entries = sm.getEntries();
const a1 = entries.find((e) => e.message?.content?.[0]?.text === 'A1');
const a2 = entries.find((e) => e.message?.content?.[0]?.text === 'A2 reused');
const firstLabel = entries.find((e) => e.type === 'label' && e.label === 'first-A1');
const compaction = entries.find((e) => e.type === 'compaction');
if (firstLabel?.targetId !== a1.id) fail('the first label names ' + firstLabel?.targetId + ', not A1 (' + a1.id + ')');
if (sm.getLabel(a1.id) !== 'first-A1') fail('A1 has the label ' + sm.getLabel(a1.id));
if (sm.getLabel(a2.id) !== 'second-A2') fail('A2 has the label ' + sm.getLabel(a2.id));
if (compaction?.firstKeptEntryId !== a2.id) fail('the compaction keeps from ' + compaction?.firstKeptEntryId + ', not A2 (' + a2.id + ')');
"

check "one id repeated 20,000 times loads in under 2 seconds" "${COMMON}
import { writeFileSync } from 'node:fs';
const file = process.env.SESSIONS + '/repeated.jsonl';
const t = new Date(Date.UTC(2026, 0, 1)).toISOString();
const lines = [{ type: 'session', version: 3, id: 'repeated', timestamp: t, cwd: '/tmp' }];
for (let i = 0; i < 20000; i += 1) lines.push({ type: 'message', id: 'dddd0000', parentId: i === 0 ? null : 'dddd0000', timestamp: t, message: { role: 'user', content: [{ type: 'text', text: 'R' + i }], timestamp: i } });
writeFileSync(file, lines.map((l) => JSON.stringify(l)).join('\n') + '\n');
const started = Date.now();
const sm = open(file);
const elapsed = Date.now() - started;
if (elapsed > 2000) fail('the load took ' + elapsed + ' ms');
if (sm.getBranch().length !== 20000) fail('a branch of ' + sm.getBranch().length);
"

# 7. Every Pi session open in the packages (not tests or comments) goes through the repair.
if raw_opens="$(node -e '
const fs = require("fs"); const path = require("path");
const found = [];
const walk = (dir) => { for (const name of fs.readdirSync(dir)) { const p = path.join(dir, name); if (fs.statSync(p).isDirectory()) walk(p); else if (/\.ts$/.test(name) && !/\.test\.ts$/.test(name)) fs.readFileSync(p, "utf8").split("\n").forEach((line, i) => { const code = line.trim(); if (code.startsWith("*") || code.startsWith("//") || code.startsWith("/*")) return; for (const m of code.matchAll(/SessionManager\.open\(/g)) { if (!code.slice(0, m.index).endsWith("openPiSessionManager(() => modules.")) found.push(`${p}:${i + 1}`); } }); } };
for (const pkg of fs.readdirSync("packages")) if (fs.existsSync(`packages/${pkg}/src`)) walk(`packages/${pkg}/src`);
const wrapped = fs.readFileSync("packages/mindstone-gateway/src/pi-session-executor.ts", "utf8").split("openPiSessionManager(() => modules.SessionManager.open(").length - 1;
if (wrapped < 4) found.push(`only ${wrapped} wrapped opens in pi-session-executor.ts (expected the turn, the rewind reopen, the stopped reply and the compaction)`);
console.log(found.join(" "));
if (found.length) process.exit(1);
')"; then
  echo "ok every Pi session open in the packages goes through the repair"
else
  echo "FAIL every Pi session open in the packages goes through the repair: ${raw_opens}"; FAILED=$((FAILED + 1))
fi

# 8. Through the gateway. The stub model records what it is sent (system prompt left out) and numbers its replies; a
# control file can hold its first chunk back or slow the rest down, so a client can leave or stop part way.
export STUB_CTL="${TEMP_RUNTIME}/stub-ctl.json" STUB_RECORD="${TEMP_RUNTIME}/stub-record.jsonl"
echo '{}' >"${STUB_CTL}"
: >"${STUB_RECORD}"
cat >"${TEMP_RUNTIME}/stub.mjs" <<'STUB'
import { appendFileSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const textOf = (content) => (typeof content === "string" ? content : Array.isArray(content) ? content.map((part) => part?.text ?? "").join("") : "");
let count = 0;
const server = createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => (raw += chunk));
  req.on("end", async () => {
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "stub-model", object: "model", owned_by: "stub" }] }));
      return;
    }
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch { body = {}; }
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const summary = messages.some((m) => (m.role === "system" || m.role === "developer") && textOf(m.content).includes("context summarization assistant"));
    let ctl = {};
    try { ctl = JSON.parse(readFileSync(process.env.STUB_CTL, "utf8") || "{}"); } catch { ctl = {}; }
    count += 1;
    const n = count;
    if (!summary) appendFileSync(process.env.STUB_RECORD, JSON.stringify(messages.filter((m) => m.role === "user" || m.role === "assistant").map((m) => ({ role: m.role, text: textOf(m.content) }))) + "\n");
    const parts = summary ? ["SUMMARY of the conversation so far."] : [`R${n} part one. `, `STUB-OK local route verified (R${n})`];
    const usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
    if (!body.stream) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: `c${n}`, object: "chat.completion", created: 1, model: "stub-model", choices: [{ index: 0, message: { role: "assistant", content: parts.join("") }, finish_reason: "stop" }], usage }));
      return;
    }
    const chunk = (delta, finish) => `data: ${JSON.stringify({ id: `c${n}`, object: "chat.completion.chunk", created: 1, model: "stub-model", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    res.writeHead(200, { "content-type": "text/event-stream" });
    if (!summary && ctl.firstDelayMs) await sleep(ctl.firstDelayMs);
    if (res.destroyed) return;
    res.write(chunk({ role: "assistant", content: parts[0] }, null));
    if (!summary && ctl.restDelayMs) await sleep(ctl.restDelayMs);
    if (res.destroyed) return;
    for (const part of parts.slice(1)) res.write(chunk({ content: part }, null));
    res.write(chunk({}, "stop"));
    res.write(`data: ${JSON.stringify({ id: `c${n}`, object: "chat.completion.chunk", created: 1, model: "stub-model", choices: [], usage })}\n\n`);
    res.end("data: [DONE]\n\n");
  });
});
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
STUB
node "${TEMP_RUNTIME}/stub.mjs" >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_URL="http://127.0.0.1:$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")/v1"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { copyFileSync } from "node:fs";
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
import { piSessionFileForKey } from "./packages/mindstone-gateway/src/index.ts";
const result = upsertIsolatedProvider(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`, "stub", { name: "stub", baseUrl: process.env.STUB_URL!, api: "openai-completions", apiKey: "stub-synthetic-key", models: [{ id: "stub-model", contextWindow: 128000, maxTokens: 4096 }] });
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
export BASE="http://127.0.0.1:${GATEWAY_PORT}"
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
answer="$(curl -s -m 30 -X POST -H "Authorization: Bearer pi-session-ids-smoke-token" -H 'content-type: application/json' \
  -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: conv-stuck" \
  -d '{"model":"mindstone/default","messages":[{"role":"user","content":"TURN-9 after the repair"}]}' "${BASE}/v1/chat/completions" || true)"
if [[ "${answer}" == *"STUB-OK local route verified"* ]]; then
  echo "ok a gateway turn on a stuck conversation is answered"
else
  echo "FAIL a gateway turn on a stuck conversation is answered: ${answer:0:300} $(tail -3 "${TEMP_RUNTIME}/gateway.log" | tr '\n' ' ' | cut -c1-300)"; FAILED=$((FAILED + 1))
fi
repair_line="$(grep "repaired the session tree in memory" "${TEMP_RUNTIME}/gateway.log" | head -1 || true)"
if [[ "${repair_line}" =~ session=[0-9a-f]{12}[[:space:]] && "${repair_line}" != *pi-sessions* && "${repair_line}" != *.jsonl* ]]; then
  echo "ok the gateway log says the session was repaired, without the session's file name"
else
  echo "FAIL the gateway log says the session was repaired, without the session's file name: ${repair_line:-no line}"; FAILED=$((FAILED + 1))
fi

# A conversation the gateway writes, then made stuck the way the resume cap's reuse did.
export DUP_FILE CONFIG_FILE="${TEMP_RUNTIME}/mindstone/config.json"
DUP_FILE="$(node --input-type=module -e 'const { piSessionFileForKey } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`); console.log(piSessionFileForKey(process.env.SESSIONS, "agent:console:console:smoke-owner:conv-dup"));')"
set +e
node --input-type=module >"${TEMP_RUNTIME}/dup.log" 2>&1 <<'NODE'
import { readFileSync, writeFileSync, readdirSync, statSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { join } from "node:path";
let failed = 0;
const report = (name, ok, detail) => { if (ok) console.log(`ok ${name}`); else { failed += 1; console.log(`FAIL ${name}: ${String(detail).slice(0, 400)}`); } };
const ctl = (value) => writeFileSync(process.env.STUB_CTL, JSON.stringify(value));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const U = (text) => ({ role: "user", content: text });
const A = (text) => ({ role: "assistant", content: text });
const records = () => readFileSync(process.env.STUB_RECORD, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const shown = (messages) => JSON.stringify(messages.map((m) => [m.role, (m.content ?? m.text).trim().slice(0, 40)]));
const sawExactly = (since, held) => { const seen = records().slice(since); return seen.length > 0 && shown(seen.at(-1)) === shown(held) ? "" : `the model was sent ${seen.length ? shown(seen.at(-1)) : "nothing"}, the client holds ${shown(held)}`; };
async function say(messages, { leaveMs, stopAfterFirst } = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), leaveMs ?? 90000);
  let text = "";
  try {
    const response = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", signal: controller.signal, headers: { authorization: "Bearer pi-session-ids-smoke-token", "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-owner", "x-mindstone-conversation-id": "conv-dup" }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages }) });
    if (!response.ok) return { error: `status ${response.status}: ${(await response.text()).slice(0, 200)}` };
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      let at;
      while ((at = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, at).trim();
        buffer = buffer.slice(at + 1);
        if (!line.startsWith("data: ") || line === "data: [DONE]") continue;
        try { text += JSON.parse(line.slice(6)).choices?.[0]?.delta?.content ?? ""; } catch { /* not JSON */ }
      }
      if (stopAfterFirst && text) { controller.abort(); return { stopped: true, text }; }
    }
    return text ? { text } : { error: "an empty reply" };
  } catch (error) {
    return controller.signal.aborted ? { left: true, text } : { error: error.message };
  } finally {
    clearTimeout(timer);
  }
}
const healthy = async () => { try { return (await fetch(`${process.env.BASE}/health`)).ok; } catch { return false; } };
const gatewayTail = () => readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`, "utf8").trim().split("\n").slice(-3).join(" | ");

// Four turns; the first two are about 25,000 tokens each, so Pi has something to compact later (it keeps the last 20,000).
const held = [];
for (const text of [`TURN-1 ${"background ".repeat(9000)}`, `TURN-2 ${"foreground ".repeat(9000)}`, "TURN-3", "TURN-4"]) {
  held.push(U(text));
  const r = await say(held);
  if (!r.text) { report("setup: four turns on a new conversation are answered", false, JSON.stringify(r) + " " + gatewayTail()); process.exit(1); }
  held.push(A(r.text));
}
// TURN-4's entry is given TURN-1's reply's id, as the resume cap's reuse gave a new entry a dropped id.
const lines = readFileSync(process.env.DUP_FILE, "utf8").trim().split("\n").map((line) => JSON.parse(line));
const messages = lines.filter((e) => e.type === "message");
const reused = messages.filter((e) => e.message.role === "user")[3]?.id;
const reply1 = messages.filter((e) => e.message.role === "assistant")[0]?.id;
if (!reused || !reply1) { report("setup: the conversation's session file holds four turns", false, `${messages.length} messages`); process.exit(1); }
for (const e of lines) {
  if (e.id === reused) e.id = reply1;
  for (const field of ["parentId", "targetId", "firstKeptEntryId", "fromId"]) if (e[field] === reused) e[field] = reply1;
}
writeFileSync(process.env.DUP_FILE, lines.map((e) => JSON.stringify(e)).join("\n") + "\n");
const raw = spawnSync(process.execPath, ["--max-old-space-size=256", "--input-type=module", "-e", `const { SessionManager } = await import(${JSON.stringify(`${process.env.PROJECT_ROOT}/vendor/pi/packages/coding-agent/dist/core/session-manager.js`)}); const sm = SessionManager.open(process.env.DUP_FILE, process.env.SESSIONS); console.log(sm.getBranch().length);`], { timeout: 20000, encoding: "utf8" });
report("control: without the repair the conversation's session file can't be loaded", raw.status !== 0, `Pi loaded it: ${raw.stdout.trim()} entries`);

// First, while the conversation's newest entries still lead back through the reused id (a walk without the repair
// loops there): a reply stopped after its first part is shown, kept through a reopen.
const now = [...held, U("TURN-5 stopped part way")];
let since;
let r;
ctl({ restDelayMs: 4000 });
r = await say(now, { stopAfterFirst: true });
await sleep(4500);
ctl({});
now.push(A(r.text ?? ""), U("TURN-6 after the stop"));
since = records().length;
const afterStop = await say(now);
report("a reply stopped part way on a stuck conversation is kept, and the next turn is sent it", r.stopped && afterStop.text && !sawExactly(since, now), !r.stopped ? `not stopped: ${JSON.stringify(r)}` : afterStop.text ? sawExactly(since, now) : JSON.stringify(afterStop) + " " + gatewayTail());
now.push(A(afterStop.text ?? ""));

// The gateway's own compaction: auto_compact with an emergency handoff, on a window the conversation is well over.
const config = JSON.parse(readFileSync(process.env.CONFIG_FILE, "utf8"));
const plain = JSON.stringify(config, null, 2);
config.agents.default.contextWindowTokens = 4000;
config.contextManagement = { mode: "auto_compact", checkpointWarningPercent: 20, compactTargetPercent: 30, keepRecentTokens: 120, emergencyAutoHandoff: true };
writeFileSync(process.env.CONFIG_FILE, JSON.stringify(config, null, 2));
now.push(U("TURN-7 with the handoff on"));
const compacted = await say(now);
const compactionResult = () => {
  const found = [];
  const walk = (dir) => { for (const name of readdirSync(dir)) { const p = join(dir, name); if (statSync(p).isDirectory()) walk(p); else if (name.endsWith(".jsonl")) for (const line of readFileSync(p, "utf8").split("\n")) { if (!line.includes("auto_compact_required")) continue; try { const entry = JSON.parse(line); if (entry.metadata?.compaction) found.push(entry.metadata.compaction); } catch { /* torn */ } } } };
  walk(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/transcripts`);
  return found.at(-1);
};
let result;
for (let i = 0; i < 60 && !result; i += 1) { result = compactionResult(); if (!result) await sleep(500); }
const compactionEntries = readFileSync(process.env.DUP_FILE, "utf8").split("\n").filter((line) => line.includes('"type":"compaction"')).length;
report("the gateway's compaction on a stuck conversation completes", result?.reason === "pi_agent_session_compact_completed" && compactionEntries > 0 && (await healthy()), `compaction ${result?.reason} ${JSON.stringify(result?.details?.error ?? null).slice(0, 200)}; ${compactionEntries} compaction entries in the session file; turn ${JSON.stringify(compacted).slice(0, 100)}; ${gatewayTail()}`);
writeFileSync(process.env.CONFIG_FILE, plain);
if (compacted.text) now.push(A(compacted.text));
now.push(U("TURN-8 after the compaction"));
r = await say(now);
report("after the compaction the next turn on it is answered", Boolean(r.text), JSON.stringify(r) + " " + gatewayTail());

// Then a regenerate of TURN-2 (the same question again, its reply gone): the session goes back to TURN-1's reply, the
// entry that is renamed in memory. The session's newest entries then name that entry by its new name.
const [u1, a1, u2] = held;
since = records().length;
r = await say([u1, a1, u2]);
report("a regenerate to a renamed entry on a stuck conversation is answered, and the model is sent the conversation up to it", r.text && !sawExactly(since, [u1, a1, u2]), r.text ? sawExactly(since, [u1, a1, u2]) : JSON.stringify(r) + " " + gatewayTail());
const later = [u1, a1, u2, A(r.text ?? ""), U("TURN-3 after the regenerate")];
since = records().length;
r = await say(later);
report("the next turn after it is sent the conversation the client holds (the rename is the same on the next load)", r.text && !sawExactly(since, later), r.text ? sawExactly(since, later) : JSON.stringify(r) + " " + gatewayTail());
later.push(A(r.text ?? ""));

// A regenerate of that turn the client leaves before anything is shown: the turn is put back through a reopen.
ctl({ firstDelayMs: 4000 });
r = await say(later.slice(0, -1), { leaveMs: 1000 });
await sleep(4500);
ctl({});
later.push(U("TURN-4 after a regenerate the client left"));
since = records().length;
const afterLeft = await say(later);
report("a regenerate the client leaves on a stuck conversation is put back, and the next turn is sent the conversation the client holds", r.left && afterLeft.text && !sawExactly(since, later), !r.left ? `the client didn't leave: ${JSON.stringify(r)}` : afterLeft.text ? sawExactly(since, later) : JSON.stringify(afterLeft) + " " + gatewayTail());
later.push(A(afterLeft.text ?? ""));

process.exit(failed > 0 ? 1 : 0);
NODE
set -e
cat "${TEMP_RUNTIME}/dup.log"
FAILED=$((FAILED + $(grep -c "^FAIL " "${TEMP_RUNTIME}/dup.log" || true)))
# A gateway check that wasn't reached (the gateway crashed, or the setup failed) is a FAIL of its own, so a run always
# reports all 16 checks: scripts/smoke-pi-session-ids-mutation.sh counts a kill only when it did.
while IFS= read -r name; do
  grep -qF -e "ok ${name}" -e "FAIL ${name}" "${TEMP_RUNTIME}/dup.log" || { echo "FAIL ${name}: not reached"; FAILED=$((FAILED + 1)); }
done <<'NAMES'
control: without the repair the conversation's session file can't be loaded
a reply stopped part way on a stuck conversation is kept, and the next turn is sent it
the gateway's compaction on a stuck conversation completes
after the compaction the next turn on it is answered
a regenerate to a renamed entry on a stuck conversation is answered, and the model is sent the conversation up to it
the next turn after it is sent the conversation the client holds (the rename is the same on the next load)
a regenerate the client leaves on a stuck conversation is put back, and the next turn is sent the conversation the client holds
NAMES

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed"; exit 1; fi
echo "Pi session ids smoke test passed."
