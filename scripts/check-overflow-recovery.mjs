// Direct checks for the overflow recovery smoke (scripts/smoke-overflow-recovery.sh), run against the built
// vendored Pi in dist. Usage: node scripts/check-overflow-recovery.mjs <case>. Exits 0 when the case holds,
// 1 with a reason on stderr when it does not.
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const pi = (path) => import(pathToFileURL(resolve(root, "vendor/pi/packages", path)).href);
const fail = (reason) => {
  console.error(reason);
  process.exit(1);
};

const WINDOW = 128000;
const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
const usage = (input, output) => ({ input, output, cacheRead: 0, cacheWrite: 0, totalTokens: input + output, cost: zeroCost });
const assistant = (content, stopReason, input = 0, output = 0) => ({
  role: "assistant",
  content,
  api: "openai-completions",
  provider: "stub",
  model: "stub-model",
  usage: usage(input, output),
  stopReason,
  timestamp: Date.now(),
});
const model = { id: "stub-model", name: "stub-model", provider: "stub", api: "openai-completions", baseUrl: "http://127.0.0.1:1/v1", reasoning: false, input: ["text"], cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: WINDOW, maxTokens: 4096 };

/** A stream function that records each summary request and answers it, or reports overflow the way a full window does. */
function summaryStream({ ratio, overflowAbove }) {
  const requests = [];
  const streamFn = async (_model, context, options) => {
    const chars = (context.systemPrompt ?? "").length + JSON.stringify(context.messages).length;
    const providerTokens = Math.ceil((chars / 4) * ratio);
    const maxTokens = options?.maxTokens ?? 0;
    requests.push({ providerTokens, maxTokens });
    const overflow = overflowAbove !== undefined && providerTokens + maxTokens > overflowAbove;
    const message = overflow
      ? assistant([{ type: "text", text: "" }], "length", Math.min(providerTokens, WINDOW), 1)
      : assistant([{ type: "text", text: `summary ${requests.length}` }], "stop", providerTokens, 4);
    return { result: async () => message };
  };
  return { requests, streamFn };
}

const filler = (n) => {
  const unit = "overflow direct check filler 0123456789 abcdefghijklmnopqrstuvwxyz. ";
  let s = "";
  while (s.length < n) s += unit;
  return s.slice(0, n);
};
const conversation = (turns, charsPerMessage) => {
  const messages = [];
  for (let i = 0; i < turns; i += 1) {
    messages.push({ role: "user", content: [{ type: "text", text: `TURN-${i} ${filler(charsPerMessage)}` }], timestamp: i });
    messages.push(assistant([{ type: "text", text: `ACK TURN-${i} ${filler(charsPerMessage)}` }], "stop", 1000, 10));
  }
  return messages;
};

const cases = {
  async "near-zero-length"() {
    const { isContextOverflow } = await pi("ai/dist/utils/overflow.js");
    if (!isContextOverflow(assistant([], "length", 126720, 1), WINDOW, 4096)) fail("a 1-token length stop at a full window was not overflow");
    if (isContextOverflow(assistant([], "length", 1000, 1), WINDOW, 4096)) fail("a 1-token length stop far below the window was overflow");
    if (isContextOverflow(assistant([], "stop", 126720, 1), WINDOW, 4096)) fail("a normal stop was overflow");
  },
  async "output-cap"() {
    const { isContextOverflow } = await pi("ai/dist/utils/overflow.js");
    if (isContextOverflow(assistant([], "length", 126720, 32), WINDOW, 32)) fail("a reply that used its whole 32-token output limit was counted as overflow");
    if (!isContextOverflow(assistant([], "length", 126720, 0), WINDOW, 32)) fail("zero output at a full window was not overflow");
  },
  async "summary-scale"() {
    // 68,000 characters/4 tokens of history: fits one request by characters/4, overflows at a provider counting 2x.
    const { generateSummaryWithUsage } = await pi("coding-agent/dist/core/compaction/compaction.js");
    const { requests, streamFn } = summaryStream({ ratio: 2 });
    await generateSummaryWithUsage(conversation(34, 4000), model, 20000, "key", undefined, undefined, undefined, undefined, undefined, streamFn, undefined, undefined, undefined, undefined, { providerScale: 2 });
    if (requests.length < 2) fail(`expected the span in parts at 2x provider counting, got ${requests.length} request(s)`);
    const over = requests.filter((r) => r.providerTokens + r.maxTokens > WINDOW);
    if (over.length > 0) fail(`summary requests over the window with their output: ${JSON.stringify(over)}`);
  },
  async "summary-split"() {
    // No provider scale given: a part the provider reports as overflowing is split and sent again.
    const { generateSummaryWithUsage } = await pi("coding-agent/dist/core/compaction/compaction.js");
    const { requests, streamFn } = summaryStream({ ratio: 2, overflowAbove: WINDOW });
    let text;
    try {
      ({ text } = await generateSummaryWithUsage(conversation(34, 4000), model, 20000, "key", undefined, undefined, undefined, undefined, undefined, streamFn));
    } catch (error) {
      fail(`the summary failed instead of splitting the overflowing part: ${error.message}`);
    }
    if (!/^summary \d+$/.test(text)) fail(`unexpected summary text: ${text}`);
    if (!requests.some((r) => r.providerTokens + r.maxTokens > WINDOW)) fail("the check never sent an overflowing part");
  },
  async "tool-arguments"() {
    // A kept tool call with a 600,000-character argument: the fallback must shorten the arguments to fit.
    const { prepareOverflowFallbackCompaction } = await pi("coding-agent/dist/core/compaction/compaction.js");
    const { SessionManager } = await pi("coding-agent/dist/core/session-manager.js");
    const session = SessionManager.inMemory(root);
    session.appendMessage({ role: "user", content: [{ type: "text", text: "TURN-01 write the file" }], timestamp: 1 });
    const callId = "call_big";
    session.appendMessage(assistant([{ type: "toolCall", id: callId, name: "write", arguments: { path: "big.txt", content: filler(600000) } }], "toolUse", 1000, 10));
    session.appendMessage({ role: "toolResult", toolCallId: callId, toolName: "write", content: [{ type: "text", text: "wrote big.txt" }], isError: false, timestamp: 3 });
    const fallback = prepareOverflowFallbackCompaction(session.getBranch(), WINDOW, "summary failed", { overheadTokens: 500 });
    if (!fallback) fail("no fallback was prepared");
    const target = fallback.details.fallback.targetTokens;
    if (fallback.estimatedTokensAfter > target) fail(`the fallback kept ${fallback.estimatedTokensAfter} tokens for a target of ${target}`);
    for (const edit of fallback.edits) session.appendContextEdit(edit.targetId, edit.replacement);
    const sent = JSON.stringify(session.buildSessionProjection().messages);
    if (sent.length > target * 4) fail(`the retained context is ${sent.length} characters for a target of ${target} tokens`);
    if (!sent.includes(callId)) fail("the shortened tool call lost its id, so its result no longer matches it");
    // The system prompt and tools count too: with 40,000 tokens of them, the kept messages get that much less room.
    const heavy = SessionManager.inMemory(root);
    for (const entry of [
      { role: "user", content: [{ type: "text", text: "TURN-02 write the file" }], timestamp: 1 },
      assistant([{ type: "toolCall", id: callId, name: "write", arguments: { path: "big.txt", content: filler(600000) } }], "toolUse", 1000, 10),
      { role: "toolResult", toolCallId: callId, toolName: "write", content: [{ type: "text", text: "wrote big.txt" }], isError: false, timestamp: 3 },
    ]) heavy.appendMessage(entry);
    const overhead = 40000;
    const withOverhead = prepareOverflowFallbackCompaction(heavy.getBranch(), WINDOW, "summary failed", { overheadTokens: overhead });
    if (!withOverhead) fail("no fallback was prepared with the system prompt and tools counted");
    for (const edit of withOverhead.edits) heavy.appendContextEdit(edit.targetId, edit.replacement);
    const kept = JSON.stringify(heavy.buildSessionProjection().messages).length / 4;
    const heavyTarget = withOverhead.details.fallback.targetTokens;
    if (kept + overhead > heavyTarget) fail(`with ${overhead} tokens of system prompt and tools, the fallback kept about ${Math.round(kept)} tokens of messages for a target of ${heavyTarget}`);
  },
  async "current-turn-cut"() {
    // One turn of 400 small tool rounds kept at a 5 percent share: no earlier turn to drop, no tool result worth a
    // note and no message worth shortening, so only step 4 can fit it, leaving out the turn's oldest rounds. It must
    // cut at a reply, never at a tool result, so no kept tool result loses the call it answers. Several sizes, so a
    // cut at any message lands on a tool result in at least one of them.
    const { prepareOverflowFallbackCompaction } = await pi("coding-agent/dist/core/compaction/compaction.js");
    const { SessionManager } = await pi("coding-agent/dist/core/session-manager.js");
    const request = "TURN-01 read every file and report";
    for (const [rounds, share] of [[400, 0.05], [401, 0.05], [400, 0.045], [399, 0.04], [402, 0.055], [403, 0.05]]) {
      const label = `${rounds} rounds at ${share}`;
      const session = SessionManager.inMemory(root);
      session.appendMessage({ role: "user", content: [{ type: "text", text: request }], timestamp: 1 });
      for (let i = 0; i < rounds; i += 1) {
        const id = `call_${i}`;
        // About 13 tokens of call (under the fallback's 64-character floor for a shortened call) and 8 of result
        // (under the note that would replace it), so neither step 2 nor step 3 can make a round smaller.
        const path = `notes/a-fairly-long-file-name-${String(i).padStart(3, "0")}.txt`;
        session.appendMessage(assistant([{ type: "toolCall", id, name: "read", arguments: { path } }], "toolUse", 1000, 10));
        session.appendMessage({ role: "toolResult", toolCallId: id, toolName: "read", content: [{ type: "text", text: `read file ${i}: 20 lines` }], isError: false, timestamp: i + 2 });
      }
      const fallback = prepareOverflowFallbackCompaction(session.getBranch(), WINDOW, "summary failed", { overheadTokens: 500, keepWindowShare: share });
      if (!fallback) fail(`${label}: no fallback was prepared`);
      const details = fallback.details.fallback;
      if (!(details.droppedCurrentTurnMessages > 0)) fail(`${label}: the fallback left out none of the current turn's messages: ${JSON.stringify(details)}`);
      if (fallback.estimatedTokensAfter > details.targetTokens) fail(`${label}: the fallback kept ${fallback.estimatedTokensAfter} tokens for a target of ${details.targetTokens}`);
      // Step 4 leaves out only as many of the oldest rounds as it needs: what is kept stays near the target.
      if (fallback.estimatedTokensAfter < details.targetTokens * 0.8) fail(`${label}: the fallback cut too deep, keeping ${fallback.estimatedTokensAfter} tokens for a target of ${details.targetTokens}`);
      if (!fallback.summary.includes(request)) fail(`${label}: the summary does not keep the current turn's request`);
      session.appendCompaction(fallback.summary, fallback.firstKeptEntryId, fallback.tokensBefore, fallback.details, false, undefined);
      for (const edit of fallback.edits) session.appendContextEdit(edit.targetId, edit.replacement);
      const sent = session.buildSessionProjection().messages.filter((message) => message.role !== "system");
      const calls = new Set();
      for (const [index, message] of sent.entries()) {
        if (message.role === "assistant") for (const block of message.content) if (block.type === "toolCall") calls.add(block.id);
        if (message.role === "toolResult" && !calls.has(message.toolCallId)) fail(`${label}: kept message ${index} is a tool result for ${message.toolCallId}, whose call was left out`);
      }
    }
  },
  async "window-ratio"() {
    // The sliding window (gateway) counts characters/4 times the margin, held in [1.0, 1.5]. A provider counting 2.0x
    // must still make it cut, and a reply kept across a compaction and a retry must not inflate the next count.
    const ext = await import(pathToFileURL(resolve(root, "packages/mindstone-gateway/dist/pi-context-pruning-extension.js")).href);
    let clock = 1000;
    const user = (n) => ({ role: "user", content: [{ type: "text", text: "x".repeat(n) }], timestamp: clock++ });
    const reply = (input) => ({ role: "assistant", content: [{ type: "text", text: "y".repeat(40) }], provider: "p", model: "m", stopReason: "stop", usage: { input, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: input + 10 }, timestamp: clock++ });
    const systemChars = 400;
    const estimate = (messages) => Math.ceil(systemChars / 4) + messages.reduce((n, m) => n + Math.ceil(ext.windowMessageChars(m) / 4) + 4, 0);
    const harness = (session, modelId = "m") => {
      let handler;
      ext.createMindStoneContextPruningExtension({ mode: "sliding_window", minRecentMessages: 1 })({ on: (event, h) => { if (event === "context") handler = h; }, getAllTools: () => [], getActiveTools: () => [] });
      const ctx = { model: { contextWindow: WINDOW, maxTokens: 4096, provider: "p", id: modelId }, getSystemPrompt: () => "s".repeat(systemChars), sessionManager: { getSessionId: () => session } };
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
    // A provider counting 2.0x: request B is under the ceiling at the 1.5 margin and over it at the provider's ratio.
    {
      const run = harness(`ratio-${process.pid}`);
      const messages = [user(160000)];
      run(messages);
      messages.push(reply(estimate(messages) * 2));
      messages.push(user(100000));
      const { result, log } = run(messages);
      if (!result?.messages) fail("a provider counting 2.0x did not make the window cut request B");
      if (!/provider ratio 2\.00/.test(log)) fail(`the cut did not use the provider ratio: ${log}`);
      // Pi's overflow recovery reads the same ratio, paired with what was sent, from the handler's result.
      if (!(Math.abs((result.providerScale ?? 0) - 2) < 0.01)) fail(`the window did not report the provider's ratio to Pi: ${result.providerScale}`);
    }
    // A reply kept across a compaction, then a retry with no new reply: the ratio stays the one its own request gave.
    {
      const run = harness(`stale-${process.pid}`);
      const first = [user(480000)];
      run(first);
      const kept = reply(estimate(first));
      const after = [{ role: "compactionSummary", summary: "summary", tokensBefore: 120000, timestamp: clock++ }, kept, user(160000)];
      const b = run(after);
      if (b.result?.messages) fail(`the request after the compaction was cut: ${b.log}`);
      const c = run(after);
      if (c.result?.messages) fail(`the retry was cut, so the kept reply's count was paired with a smaller request: ${c.log}`);
    }
    // A model switch: the ratio learned on one model's tokenizer is not used for the next model's request. Model m
    // learns a 2.0 ratio on its second request; the third request, cut at that ratio and not at 1.10, goes to m2.
    {
      const learn = (session) => {
        const run = harness(session);
        const messages = [user(160000)];
        run(messages);
        messages.push(reply(estimate(messages) * 2));
        messages.push(user(20000));
        const learned = run(messages);
        if (!(Math.abs((learned.result?.providerScale ?? 0) - 2) < 0.01)) fail(`model m did not learn the provider's 2.0 ratio: ${learned.result?.providerScale}`);
        messages.push(reply(estimate(messages) * 2));
        messages.push(user(60000));
        return messages;
      };
      // The control: on model m itself the third request is cut, so the switch below is a case the old ratio decides.
      const control = `switch-control-${process.pid}`;
      const same = harness(control)(learn(control));
      if (!same.result?.messages) fail(`the third request was not one the 2.0 ratio cuts, so the switch case proves nothing: ${same.log}`);
      const session = `switch-${process.pid}`;
      const { result, log } = harness(session, "m2")(learn(session));
      if (result?.messages) fail(`after a model switch the window cut with the old model's ratio: ${log}`);
      if (result?.providerScale !== undefined) fail(`after a model switch the window reported the old model's ratio to Pi: ${result.providerScale}`);
    }
  },
};

const name = process.argv[2];
const run = cases[name];
if (!run) fail(`unknown case ${name}; known: ${Object.keys(cases).join(", ")}`);
await run();
