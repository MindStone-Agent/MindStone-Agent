#!/usr/bin/env bash
# The sliding window's counting rules, checked directly on the built extension (#519 review). No gateway, no port, no
# model: the extension's context handler is called with messages built here.
#   - each kind of message content counts what the provider is sent: text, thinking, a tool call's name and arguments,
#     an image at 4,800 characters, a compaction or branch summary's text, a shell run's command and output;
#   - the margin is held at 1.50 against a provider counting 2.0 times characters / 4;
#   - a request the window doesn't cut comes back untouched (no usage rewrite);
#   - a retry (no new reply since the last request) keeps the margin instead of pairing a stale reply with it;
#   - in sliding_window mode the session's reply budget is the window's reservation; not in auto_compact mode.
# Each check prints "FAIL <name>" when it fails (scripts/smoke-window-counting-mutation.sh reads them).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Window counting smoke test (#519) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone >/dev/null
node --input-type=module - "${PROJECT_ROOT}" <<'NODE'
const root = process.argv[2];
const ext = await import(`${root}/packages/mindstone-gateway/dist/pi-context-pruning-extension.js`);
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const chars = (message) => (typeof ext.windowMessageChars === "function" ? ext.windowMessageChars(message) : NaN);

// Counting rules: each part's characters plus the role's name.
check("text counts its characters", chars({ role: "user", content: [{ type: "text", text: "a".repeat(100) }] }) === 4 + 100, chars({ role: "user", content: [{ type: "text", text: "a".repeat(100) }] }));
check("thinking counts its characters", chars({ role: "assistant", content: [{ type: "thinking", thinking: "b".repeat(300) }] }) === 9 + 300, chars({ role: "assistant", content: [{ type: "thinking", thinking: "b".repeat(300) }] }));
const call = { type: "toolCall", id: "c1", name: "search_tickets", arguments: { query: "c".repeat(200) } };
check("a tool call counts its name and arguments", chars({ role: "assistant", content: [call] }) === 9 + "search_tickets".length + JSON.stringify(call.arguments).length, chars({ role: "assistant", content: [call] }));
check("an image counts 4,800 characters", chars({ role: "user", content: [{ type: "image", data: "aGVsbG8=", mimeType: "image/png" }] }) === 4 + 4800, chars({ role: "user", content: [{ type: "image", data: "aGVsbG8=", mimeType: "image/png" }] }));
check("a compaction summary counts its text", chars({ role: "compactionSummary", summary: "d".repeat(6000), tokensBefore: 1 }) === "compactionSummary".length + 6000, chars({ role: "compactionSummary", summary: "d".repeat(6000), tokensBefore: 1 }));
check("a branch summary counts its text", chars({ role: "branchSummary", summary: "e".repeat(500), fromId: "x" }) === "branchSummary".length + 500, chars({ role: "branchSummary", summary: "e".repeat(500), fromId: "x" }));
check("a shell run counts its command and output", chars({ role: "bashExecution", command: "ls -la", output: "f".repeat(700) }) === "bashExecution".length + 6 + 700, chars({ role: "bashExecution", command: "ls -la", output: "f".repeat(700) }));

// A harness around the context handler, with the session and model a test names.
const W = 128_000;
let clock = 1_000;
const user = (n) => ({ role: "user", content: [{ type: "text", text: "x".repeat(n) }], timestamp: clock++ });
const reply = (input, n = 40) => ({ role: "assistant", content: [{ type: "text", text: "y".repeat(n) }], provider: "p", model: "m", stopReason: "stop", usage: { input, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: input + 10 }, timestamp: clock++ });
const harness = (session, systemChars = 40_000) => {
  let handler;
  ext.createMindStoneContextPruningExtension({ mode: "sliding_window" })({ on: (event, h) => { if (event === "context") handler = h; }, getAllTools: () => [], getActiveTools: () => [] });
  const ctx = { model: { contextWindow: W, maxTokens: 16384, provider: "p", id: "m" }, getSystemPrompt: () => "s".repeat(systemChars), sessionManager: { getSessionId: () => session } };
  return (messages) => {
    const lines = [];
    const original = console.info;
    console.info = (line) => lines.push(String(line));
    try {
      return { result: handler({ type: "context", messages }, ctx), log: lines.join("\n") };
    } finally {
      console.info = original;
    }
  };
};
// The window's own estimate of a list of messages plus the system prompt (characters / 4 + 4 per message).
const estimate = (messages, systemChars = 40_000) => Math.ceil(systemChars / 4) + messages.reduce((n, m) => n + Math.ceil(chars(m) / 4) + 4, 0);
const marginOf = (log) => (log.match(/margin (calibrated|fixed) (\d\.\d\d)/) ?? [])[0] ?? "(no cut)";

// The margin's upper bound: a provider counting 2.0 times the window's estimate.
{
  const run = harness("ratio-2");
  const messages = [];
  for (let i = 0; i < 25; i += 1) { messages.push(user(16_000)); messages.push(reply(0)); }
  messages.pop();
  run(messages);
  messages.push(reply(Math.round(estimate(messages) * 2)));
  messages.push(user(16_000));
  const { log } = run(messages);
  check("the margin is held at 1.50 against a provider counting 2.0 times", /margin calibrated 1\.50/.test(log), marginOf(log));
}

// A request the window doesn't cut comes back untouched.
{
  const run = harness("uncut");
  const messages = [user(1000), reply(500), user(1000)];
  const { result } = run(messages);
  check("a request the window doesn't cut comes back untouched (no usage rewrite)", result === undefined, JSON.stringify(result)?.slice(0, 200));
}

// A cut request: the last kept reply carries the window's count; the input messages aren't changed.
{
  const run = harness("cut");
  const messages = [];
  for (let i = 0; i < 25; i += 1) { messages.push(user(16_000)); messages.push(reply(150_000)); }
  messages.pop();
  const before = JSON.stringify(messages);
  const { result } = run(messages);
  const kept = result?.messages ?? [];
  const lastReply = [...kept].reverse().find((m) => m.role === "assistant");
  check("on a cut request the last kept reply carries the window's count, and the input isn't changed", Boolean(lastReply) && lastReply.usage.input < 128_000 && lastReply.usage.totalTokens === lastReply.usage.input && JSON.stringify(messages) === before, JSON.stringify(lastReply?.usage ?? null));
}

// A retry: Pi drops a failed attempt, so the next request has no new reply. The margin stays what the last reply gave.
{
  const run = harness("retry");
  const messages = [];
  // Request A is under the ceiling (not cut), so the window remembers its whole estimate; B and the retry are cut.
  for (let i = 0; i < 17; i += 1) { messages.push(user(16_000)); messages.push(reply(0)); }
  messages.pop();
  const a = run(messages); // request A
  if (a.log) console.log(`note: request A was cut (${a.log})`);
  messages.push(reply(Math.round(estimate(messages) * 1.3))); // A's reply, counted 1.3x
  messages.push(user(16_000));
  const b = run(messages); // request B: calibrated from A's reply
  messages.push(user(120_000)); // B failed; the retry carries a large tool result, and no new reply
  const c = run(messages);
  check("calibration pairs a reply with its own request", /margin calibrated 1\.(29|30|31)/.test(b.log), marginOf(b.log));
  check("a retry keeps the margin (no new reply since the last request)", marginOf(c.log) === marginOf(b.log), `B ${marginOf(b.log)}, retry ${marginOf(c.log)}`);
}

// The session's reply budget.
{
  const session = typeof ext.windowSessionModel === "function" ? ext.windowSessionModel : () => ({ maxTokens: NaN });
  check("sliding_window on a 32,768 window: the reply budget is the window's reservation (8,192)", session({ contextWindow: 32_768, maxTokens: 16_384 }, { mode: "sliding_window" }).maxTokens === 8192, session({ contextWindow: 32_768, maxTokens: 16_384 }, { mode: "sliding_window" }).maxTokens);
  check("sliding_window on a 128,000 window: the reply budget stays 16,384", session({ contextWindow: 128_000, maxTokens: 16_384 }, { mode: "sliding_window" }).maxTokens === 16384, session({ contextWindow: 128_000, maxTokens: 16_384 }, { mode: "sliding_window" }).maxTokens);
  // The model info the gateway reports (listModels, the reply's model): the effective limit, not the catalog's.
  const executor_ = await import(`${root}/packages/mindstone-gateway/dist/pi-session-executor.js`);
  if (typeof executor_.toModelInfo === "function") {
    const info = (maxTokens, contextWindow, mode) => executor_.toModelInfo({ provider: "p", id: "m", name: "m", contextWindow, maxTokens }, { mode });
    const capped = info(64_000, 200_000, "sliding_window").maxOutputTokens;
    check("model info, sliding_window: a model whose maxTokens is above a quarter of its window reports the capped value (50,000)", capped === 50_000, capped);
    const small = info(16_384, 128_000, "sliding_window").maxOutputTokens;
    check("model info, sliding_window: a model under the cap reports its maxTokens", small === 16_384, small);
    const auto = info(64_000, 200_000, "auto_compact").maxOutputTokens;
    check("model info, auto_compact: the catalog's maxTokens", auto === 64_000, auto);
  } else check("model info: toModelInfo is exported", false, "not exported");
  // The same through the executor's listModels, over an isolated models.json: each call site passes the configured policy.
  {
    const fs = await import("node:fs");
    const os = await import("node:os");
    const path = await import("node:path");
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mindstone-model-info-"));
    try {
      fs.writeFileSync(path.join(dir, "models.json"), JSON.stringify({ providers: { capsmoke: { baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "synthetic", models: [{ id: "big-reply", contextWindow: 200_000, maxTokens: 64_000 }] } } }));
      const listed = async (contextManagement) => {
        const executor = new executor_.PiSessionExecutor({ projectRoot: root, agentDir: dir, sessionDir: path.join(dir, "sessions"), contextManagement });
        return (await executor.listModels()).find((m) => m.id === "capsmoke/big-reply")?.maxOutputTokens;
      };
      const viaSliding = await listed({ mode: "sliding_window" });
      const viaAuto = await listed({ mode: "auto_compact" });
      check("listModels, sliding_window: the capped value (50,000)", viaSliding === 50_000, viaSliding);
      check("listModels, auto_compact: the catalog value (64,000)", viaAuto === 64_000, viaAuto);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }
  check("auto_compact: the reply budget isn't changed", session({ contextWindow: 32_768, maxTokens: 16_384 }, { mode: "auto_compact" }).maxTokens === 16384, session({ contextWindow: 32_768, maxTokens: 16_384 }, { mode: "auto_compact" }).maxTokens);
}
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
NODE
echo "Window counting smoke test passed."
