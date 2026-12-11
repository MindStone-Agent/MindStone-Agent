#!/usr/bin/env bash
# Media-placeholder tokens in text no longer break model requests.
# A fetched model card or a changelog can quote a chat template (`<｜deepseek_image｜>`,
# `<|image|>`). With an image in the same request, Ollama cloud counts two image slots for one
# image and answers 500 (measured 2026-10-28). Today's deepseek-v4.1-flash:cloud answers 500 to
# `<｜deepseek_image｜>` with no image at all (measured 2026-12-11, #549). The text stays in the
# session, so every later turn fails too. Every request is now sent with those tokens' angle
# brackets made full-width; the session keeps the original, other control tokens, tool
# definitions and signed blocks are never rewritten, and an edit or write the agent makes from the
# full-width view gets the raw tokens back before it runs, so files keep their tokens.
#
# The stub providers below behave like the cloud does now: 500 for a raw `<｜deepseek_image｜>`
# anywhere in a request, and for an image plus any raw media token; 200 otherwise. They run real
# Pi (vendor/pi must be built: npm run build:pi). Each section runs even if an earlier one
# failed, and the script fails if any did.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-control-tokens.XXXXXX")"
cleanup() { rm -rf "${TEMP_ROOT}"; }
trap cleanup EXIT
export TEMP_ROOT

cd "${PROJECT_ROOT}" || exit 1
echo "== Model control tokens smoke test =="
npm run build:mindstone >/dev/null || { echo "FAIL npm run build:mindstone"; exit 1; }

FAILED=()
section_failed() { FAILED+=("$1"); echo "FAIL section: $1"; }

echo "-- the helper, the payload hook and the Pi adapter"
npx tsx <<'TS' || section_failed "helper, hook and adapter"
import assert from "node:assert/strict";
import {
  neutralizeModelControlTokens as n,
  neutralizeModelControlTokensDeep as deep,
  neutralizeProviderPayload as hook,
  payloadCarriesImage,
} from "./packages/mindstone-core/src/index.ts";
import { guardPiSessionProviderPayloads } from "./packages/mindstone-gateway/src/pi-session-executor.ts";
import mindstoneAgentPiAdapter from "./packages/mindstone-pi-adapter/src/index.ts";

// Media placeholders are rewritten, in both shapes and any case.
assert.equal(n("a <｜deepseek_image｜> b"), "a ＜｜deepseek_image｜＞ b");
assert.equal(n("x <|image|> y"), "x ＜|image|＞ y");
assert.equal(n("<｜DEEPSEEK_IMAGE｜>"), "＜｜DEEPSEEK_IMAGE｜＞", "full-width shape, any case");
assert.equal(n("<|IMAGE_PAD|><|vision_start|><|video|><|audio_bos|><|img|>"), "＜|IMAGE_PAD|＞＜|vision_start|＞＜|video|＞＜|audio_bos|＞＜|img|＞");
const template = "{{ '<｜deepseek_image｜>' }} ... {{ '<｜deepseek_image｜>' }}";
assert.equal(n(template).match(/＜｜deepseek_image｜＞/g)?.length, 2, "every occurrence");
// Everything else is left alone: other control tokens (agents copy these into files), Gemma 4's
// one-sided tokens (they pass with an image), plain tags and ordinary text.
for (const text of [
  "<|im_end|>", "<|im_start|>user", "<｜tool▁calls▁begin｜>", "<｜begin▁of▁sentence｜><｜User｜>", "<|begin_of_text|><|eot_id|>",
  "<|image>", "<image|>", "<|turn>", "<|tool_call>",
  "hello", "a < b and c > d", "<image> [IMG] <start_of_image>", '<img src="x.png"> <div class="a|b">', "ls | grep x > out.txt", "a <| b |> c", "<||>",
]) {
  assert.equal(n(text), text, `left alone: ${text}`);
}

// The deep walk: input not modified, byte arrays kept, __proto__ keys kept, signed blocks byte-identical.
const input = { url: "u", n: 3, ok: true, none: null, list: ["<|image|>", { q: "<｜x_image｜>" }] };
assert.deepEqual(deep(input), { url: "u", n: 3, ok: true, none: null, list: ["＜|image|＞", { q: "＜｜x_image｜＞" }] });
assert.equal(input.list[0], "<|image|>", "the input is not modified");
const bytes = new Uint8Array([60, 124, 105, 124, 62]);
assert.equal((deep({ image: { bytes } }) as { image: { bytes: Uint8Array } }).image.bytes, bytes, "byte arrays (Bedrock images) are kept");
const protoArgs = JSON.parse('{"__proto__": {"x": "<|image|>"}, "y": 1}');
const protoOut = deep(protoArgs) as Record<string, unknown>;
assert.ok(Object.prototype.hasOwnProperty.call(protoOut, "__proto__"), "a __proto__ key in tool arguments is kept");
assert.equal(JSON.stringify(protoOut), '{"__proto__":{"x":"＜|image|＞"},"y":1}');
const signed = [
  { type: "thinking", thinking: "the template says <|image|>", signature: "SIGNED_abc" },
  { type: "redacted_thinking", data: "opaque <|image|>" },
  { reasoningContent: { reasoningText: { text: "<|image|>", signature: "SIG" } } },
  { text: "<|image|>", thoughtSignature: "TSIG" },
  { type: "reasoning", encrypted_content: "enc", summary: [{ type: "summary_text", text: "<|image|>" }] },
  { type: "thinking", thinking: "pi-native <|image|>", thinkingSignature: "SIGNED_pi" },
  { type: "reasoning.text", text: "<|image|>", signature: "SIG_or" },
];
const signedOut = deep(signed) as Array<Record<string, unknown>>;
assert.equal(JSON.stringify(signedOut.slice(0, 2)), JSON.stringify(signed.slice(0, 2)), "Anthropic thinking and redacted thinking are byte-identical");
assert.equal(JSON.stringify(signedOut[2]), JSON.stringify(signed[2]), "Bedrock signed reasoning is byte-identical");
assert.equal(JSON.stringify(signedOut.slice(3, 5)), JSON.stringify(signed.slice(3, 5)), "Gemini and Responses signed parts are byte-identical");
assert.equal(JSON.stringify(signedOut[5]), JSON.stringify(signed[5]), "Pi-native (pi-messages) signed thinking is byte-identical");
assert.equal(JSON.stringify(signedOut[6]), JSON.stringify(signed[6]), "OpenRouter signed reasoning_details are byte-identical");
// A "signature" field in tool arguments doesn't make them a signed block.
const toolUse = deep({ type: "tool_use", id: "t1", name: "send", input: { signature: "Best, Sam", body: "template: <|image|>" } }) as { input: { body: string } };
assert.equal(toolUse.input.body, "template: ＜|image|＞", "tool arguments with a signature field are still rewritten");

// The hook: every request is rewritten, with or without an image, and never its tool definitions.
const dataUrl = "data:image/png;base64,AAAA";
const shapes: Array<[string, unknown]> = [
  ["OpenAI completions", { messages: [{ role: "user", content: [{ type: "text", text: "<|image|>" }, { type: "image_url", image_url: { url: dataUrl } }] }] }],
  ["OpenAI Responses", { input: [{ role: "user", content: [{ type: "input_text", text: "<|image|>" }, { type: "input_image", image_url: dataUrl }] }] }],
  ["Anthropic", { system: "<|image|>", messages: [{ role: "user", content: [{ type: "text", text: "<|image|>" }, { type: "image", source: { type: "base64", media_type: "image/png", data: "AAAA" } }] }] }],
  ["Google", { contents: [{ role: "user", parts: [{ text: "<|image|>" }, { inlineData: { mimeType: "image/png", data: "AAAA" } }] }] }],
  ["Bedrock", { messages: [{ role: "user", content: [{ text: "<|image|>" }, { image: { format: "png", source: { bytes } } }] }] }],
  // Images that only appear inside a tool result, deeper than the shapes above.
  ["Anthropic tool_result", { system: "<|image|>", messages: [{ role: "user", content: [{ type: "tool_result", tool_use_id: "t", content: [{ type: "text", text: "<|image|>" }, { type: "image", source: { type: "base64", media_type: "image/png", data: "AAAA" } }] }] }] }],
  ["Bedrock toolResult", { messages: [{ role: "user", content: [{ text: "<|image|>" }, { toolResult: { toolUseId: "t", content: [{ json: { note: "x" } }, { image: { format: "png", source: { bytes } } }] } }] }] }],
];
for (const [name, payload] of shapes) {
  assert.ok(payloadCarriesImage(payload), `${name}: the image is seen`);
  const out = JSON.stringify(hook(payload), (_k, v) => (v instanceof Uint8Array ? "bytes" : v));
  assert.ok(!out.includes("<|image|>") && out.includes("＜|image|＞"), `${name}: rewritten`);
}
assert.ok(!payloadCarriesImage({ messages: [{ role: "user", content: "see data:image/png;base64,AAAA in the docs" }] }), "a data URL inside text is not an image");
assert.ok(!payloadCarriesImage({ messages: [{ role: "user", content: "data:image/png;base64,AAAA" }] }), "nor is user text that starts with one");
const withTools = { tools: [{ type: "function", function: { name: "pick", parameters: { type: "object", properties: { k: { enum: ["<|image|>"] } } } } }], toolConfig: { tools: [{ toolSpec: { name: "p", description: "<|image|>" } }] }, messages: (shapes[0][1] as { messages: unknown[] }).messages };
const toolsOut = hook(withTools) as typeof withTools;
assert.equal(JSON.stringify(toolsOut.tools), JSON.stringify(withTools.tools), "tool definitions are not rewritten");
assert.equal(JSON.stringify(toolsOut.toolConfig), JSON.stringify(withTools.toolConfig), "Bedrock toolConfig is not rewritten");
assert.ok(!JSON.stringify(toolsOut.messages).includes("<|image|>"), "the messages still are");
const googleTools = { contents: (shapes[3][1] as { contents: unknown[] }).contents, config: { systemInstruction: "<|image|>", tools: [{ functionDeclarations: [{ name: "pick", description: "<|image|>", parameters: { type: "object", properties: { k: { enum: ["<|image|>"] } } } }] }] } };
const googleOut = hook(googleTools) as typeof googleTools;
assert.equal(JSON.stringify(googleOut.config.tools), JSON.stringify(googleTools.config.tools), "Google's config.tools are not rewritten");
assert.equal(googleOut.config.systemInstruction, "＜|image|＞", "the rest of Google's config is");
// Tools added mid-session: pi-messages carries them on a system message; Responses as items.
const piTools = { messages: [
  { role: "system", content: "<|image|>", toolsAdded: [{ name: "pick", description: "<|image|>", parameters: { enum: ["<|image|>"] } }] },
  { role: "user", content: [{ type: "text", text: "<|image|>" }, { type: "image", data: "AAAA", mimeType: "image/png" }] },
  { role: "assistant", content: [{ type: "tool_use", id: "t", name: "configure", input: { toolsAdded: "<|image|>", tools: "<|image|>" } }] },
] };
const piOut = hook(piTools) as { messages: Array<Record<string, unknown>> };
assert.equal(JSON.stringify(piOut.messages[0].toolsAdded), JSON.stringify(piTools.messages[0].toolsAdded), "pi-messages toolsAdded on a system message are not rewritten");
assert.equal(piOut.messages[0].content, "＜|image|＞", "that system message's text is");
assert.ok(!JSON.stringify(piOut.messages[1].content).includes("<|image|>"), "the user content is");
assert.equal(JSON.stringify(piOut.messages[2].content), '[{"type":"tool_use","id":"t","name":"configure","input":{"toolsAdded":"＜|image|＞","tools":"＜|image|＞"}}]', "tool-call arguments named toolsAdded or tools are rewritten");
const responsesTools = { input: [
  { role: "user", content: [{ type: "input_text", text: "<|image|>" }, { type: "input_image", image_url: dataUrl }] },
  { type: "additional_tools", tools: [{ type: "function", name: "pick", description: "<|image|>", parameters: { enum: ["<|image|>"] } }] },
] };
const responsesOut = hook(responsesTools) as typeof responsesTools;
assert.equal(JSON.stringify(responsesOut.input[1]), JSON.stringify(responsesTools.input[1]), "a Responses additional_tools item is not rewritten");
assert.ok(!JSON.stringify(responsesOut.input[0]).includes("<|image|>"), "the input text is");
console.log("helper and hook: ok");

// The session guard composes with Pi's own hook (extensions' before_provider_request).
const imagePayload = shapes[0][1] as { messages: unknown[] };
const marked = { agent: { onPayload: async (payload: unknown) => ({ ...(payload as object), marked: true }) } };
guardPiSessionProviderPayloads(marked);
const markedOut = (await marked.agent.onPayload(imagePayload)) as { marked?: boolean; messages: unknown[] };
assert.equal(markedOut.marked, true, "the prior hook runs and its payload is used");
assert.ok(!JSON.stringify(markedOut).includes("<|image|>"), "and that payload is neutralized");
const passthrough = { agent: { onPayload: async () => undefined } } as { agent: { onPayload: (payload: unknown, model?: unknown) => Promise<unknown> } };
guardPiSessionProviderPayloads(passthrough);
assert.ok(!JSON.stringify(await passthrough.agent.onPayload(imagePayload)).includes("<|image|>"), "undefined from the prior hook keeps the original payload");
const injecting = { agent: { onPayload: async (payload: unknown) => ({ ...(payload as object), extra: "added by an extension: <|image|>" }) } };
guardPiSessionProviderPayloads(injecting);
const injected = (await injecting.agent.onPayload(imagePayload)) as { extra?: string };
assert.equal(injected.extra, "added by an extension: ＜|image|＞", "the guard runs after the prior hook, so text it adds is neutralized too");
console.log("session guard composition: ok");

// The Pi adapter (Pi's own agent) registers the same hook.
const handlers = new Map<string, (event: { payload: unknown }, ctx: unknown) => unknown>();
mindstoneAgentPiAdapter({ on: (event: string, handler: never) => { handlers.set(event, handler); }, registerTool: () => undefined, registerCommand: () => undefined } as never);
const adapterHook = handlers.get("before_provider_request");
assert.ok(adapterHook, "the adapter registers before_provider_request");
assert.ok(!JSON.stringify(await adapterHook({ payload: imagePayload }, {})).includes("<|image|>"), "the adapter neutralizes an image request");
console.log("pi adapter: ok");
TS

echo "-- requests with no image (#549): the hook, the session guard's compaction path and the Pi adapter"
npx tsx <<'TS' || section_failed "requests with no image (#549)"
import assert from "node:assert/strict";
import { neutralizeModelControlTokens, neutralizeProviderPayload as hook, payloadCarriesImage, restoreFileToolArguments, restoreModelControlTokens } from "./packages/mindstone-core/src/index.ts";
import { guardPiSessionProviderPayloads } from "./packages/mindstone-gateway/src/pi-session-executor.ts";
import mindstoneAgentPiAdapter from "./packages/mindstone-pi-adapter/src/index.ts";

// #549: deepseek-v4.1-flash:cloud answers 500 to <｜deepseek_image｜> with no image (2026-12-11).
const textOnly = { system: "<|image|>", messages: [{ role: "user", content: "the template uses <|image|> and <｜deepseek_image｜>, then <|im_end|>" }] };
assert.ok(!payloadCarriesImage(textOnly), "this request carries no image");
const textOut = hook(textOnly) as typeof textOnly;
assert.equal(JSON.stringify(textOut), JSON.stringify({ system: "＜|image|＞", messages: [{ role: "user", content: "the template uses ＜|image|＞ and ＜｜deepseek_image｜＞, then <|im_end|>" }] }), "a request with no image is rewritten too, media tokens only");
assert.equal(textOnly.messages[0].content, "the template uses <|image|> and <｜deepseek_image｜>, then <|im_end|>", "the input is not modified");
// The shapes #549 measured: in a user message, in a tool result with a tool defined, and in a past
// tool call's arguments (an agent that wrote the token into a file). Tool definitions stay as given,
// so an enum value that holds a token survives; signed blocks stay byte-identical.
const textTools = {
  tools: [{ type: "function", function: { name: "pick", description: "picks <｜deepseek_image｜>", parameters: { type: "object", properties: { k: { type: "string", enum: ["<｜deepseek_image｜>", "<|image|>"] } } } } }],
  messages: [
    { role: "user", content: "read the changelog" },
    { role: "assistant", content: null, tool_calls: [{ id: "c1", type: "function", function: { name: "edit", arguments: JSON.stringify({ path: "CHANGELOG.md", edits: [{ oldText: "a", newText: "a <｜deepseek_image｜>" }] }) } }] },
    { role: "tool", tool_call_id: "c1", content: "CHANGELOG.md: contains `<｜deepseek_image｜>` and <|image|>" },
    { role: "assistant", content: [{ type: "thinking", thinking: "it said <｜deepseek_image｜>", signature: "SIG" }] },
  ],
};
const textToolsOut = hook(textTools) as typeof textTools;
const textToolsWire = JSON.stringify(textToolsOut);
assert.equal(JSON.stringify(textToolsOut.tools), JSON.stringify(textTools.tools), "tool definitions in a request with no image are not rewritten (the enum survives)");
assert.equal(textToolsOut.messages[2].content, "CHANGELOG.md: contains `＜｜deepseek_image｜＞` and ＜|image|＞", "the tool result is rewritten");
assert.ok(textToolsWire.includes('a ＜｜deepseek_image｜＞') && !JSON.stringify(textToolsOut.messages[1]).includes("<｜deepseek_image｜>"), "a past tool call's arguments are rewritten");
assert.equal(JSON.stringify(textToolsOut.messages[3]), JSON.stringify(textTools.messages[3]), "a signed block is byte-identical");
const plain = { messages: [{ role: "user", content: "nothing to change: <|im_end|> <｜tool▁calls▁begin｜> a < b" }] };
assert.equal(JSON.stringify(hook(plain)), JSON.stringify(plain), "a request with no media token goes out with the same text");
console.log("hook, requests with no image: ok");

// Pi's compaction and branch summaries call the agent's stream function without onPayload. The guard
// gives those calls the neutralizer; a turn's call, which brings the session's own hook, is passed on as it is.
const seen: Array<Record<string, unknown> | undefined> = [];
const streaming = { agent: { onPayload: undefined, streamFunction: (_model: unknown, _context: unknown, options?: Record<string, unknown>) => { seen.push(options); return "stream"; } } } as { agent: { onPayload?: unknown; streamFunction: (model: unknown, context: unknown, options?: Record<string, unknown>) => unknown } };
guardPiSessionProviderPayloads(streaming as never);
assert.equal(streaming.agent.streamFunction({}, {}, { maxTokens: 5 }), "stream", "the stream function's result is returned");
const summaryHook = seen[0]?.onPayload as ((payload: unknown) => unknown) | undefined;
assert.equal(seen[0]?.maxTokens, 5, "the caller's options are kept");
assert.equal(typeof summaryHook, "function", "a call without onPayload (compaction) is given one");
assert.equal(JSON.stringify(summaryHook!({ messages: [{ role: "user", content: "<｜deepseek_image｜> <|im_end|>" }] })), JSON.stringify({ messages: [{ role: "user", content: "＜｜deepseek_image｜＞ <|im_end|>" }] }), "and it neutralizes media tokens");
const ownHook = () => "own";
streaming.agent.streamFunction({}, {}, { onPayload: ownHook });
assert.equal(seen[1]?.onPayload, ownHook, "a call that brings its own onPayload (a turn) keeps it");
streaming.agent.streamFunction({}, {});
assert.equal(typeof seen[2]?.onPayload, "function", "a call with no options at all is given one too");
console.log("session guard, compaction path: ok");

// The way back: restoreModelControlTokens undoes the rewrite for the same names, and only those.
const mixed = "a <｜deepseek_image｜> b <|image|> c <|IMAGE_PAD|> d <|im_end|> e";
assert.equal(restoreModelControlTokens(neutralizeModelControlTokens(mixed)), mixed, "restore undoes neutralize");
assert.equal(restoreModelControlTokens("＜｜deepseek_image｜＞ ＜|vision_start|＞ ＜|im_end|＞ ＜｜tool▁calls▁begin｜＞ ＜b＞"), "<｜deepseek_image｜> <|vision_start|> ＜|im_end|＞ ＜｜tool▁calls▁begin｜＞ ＜b＞", "only media-placeholder names are restored");
assert.equal(restoreModelControlTokens("plain text"), "plain text");
// restoreFileToolArguments: edit's and write's file content, in place; nothing else.
const editArgs = { path: "a/＜|image|＞.txt", edits: [{ oldText: "x ＜｜deepseek_image｜＞", newText: "y ＜|image|＞" }], oldText: "＜|img|＞", newText: "＜|video|＞" };
restoreFileToolArguments("edit", editArgs);
assert.equal(JSON.stringify(editArgs), JSON.stringify({ path: "a/＜|image|＞.txt", edits: [{ oldText: "x <｜deepseek_image｜>", newText: "y <|image|>" }], oldText: "<|img|>", newText: "<|video|>" }), "edit: edits[] and the single form restored, the path left alone");
const writeArgs = { path: "w.py", content: "T = '＜｜deepseek_image｜＞'" };
restoreFileToolArguments("write", writeArgs);
assert.equal(writeArgs.content, "T = '<｜deepseek_image｜>'", "write: content restored");
const otherArgs = { command: "echo '＜|image|＞'", content: "＜|image|＞" };
restoreFileToolArguments("bash", otherArgs);
assert.equal(otherArgs.content, "＜|image|＞", "another tool's arguments are left alone");
restoreFileToolArguments("edit", null);
restoreFileToolArguments("write", "not an object");
// The session guard restores before the session's own tool hook (extensions' tool_call) runs.
let hookSaw: unknown;
const tooling = { agent: { beforeToolCall: async (context: { args: { content: string } }) => { hookSaw = context.args.content; return { block: false }; } } } as never as { agent: { beforeToolCall: (context: unknown, signal?: AbortSignal) => Promise<unknown> } };
guardPiSessionProviderPayloads(tooling as never);
const toolContext = { toolCall: { name: "write" }, args: { path: "w", content: "＜|image|＞" } };
assert.deepEqual(await tooling.agent.beforeToolCall(toolContext), { block: false }, "the prior hook's answer is returned");
assert.equal(toolContext.args.content, "<|image|>", "the arguments the tool runs with are restored");
assert.equal(hookSaw, "<|image|>", "the prior hook sees them restored");
const bare = { agent: {} } as { agent: { beforeToolCall?: (context: unknown) => Promise<unknown> } };
guardPiSessionProviderPayloads(bare as never);
const bareContext = { toolCall: { name: "edit" }, args: { path: "e", edits: [{ oldText: "＜|image|＞", newText: "＜|image|＞ x" }] } };
assert.equal(await bare.agent.beforeToolCall!(bareContext), undefined, "with no prior hook, nothing blocks");
assert.equal(bareContext.args.edits[0].oldText, "<|image|>");
console.log("the way back, helpers and session guard: ok");

const handlers = new Map<string, (event: never, ctx: unknown) => unknown>();
mindstoneAgentPiAdapter({ on: (event: string, handler: never) => { handlers.set(event, handler); }, registerTool: () => undefined, registerCommand: () => undefined } as never);
const adapterHook = handlers.get("before_provider_request") as ((event: { payload: unknown }, ctx: unknown) => unknown) | undefined;
assert.ok(adapterHook, "the adapter registers before_provider_request");
assert.equal(JSON.stringify(await adapterHook({ payload: textOnly }, {})), JSON.stringify(textOut), "the adapter rewrites a request with no image");
const adapterToolCall = handlers.get("tool_call") as ((event: { type: string; toolName: string; toolCallId: string; input: Record<string, unknown> }, ctx: unknown) => unknown) | undefined;
assert.ok(adapterToolCall, "the adapter registers tool_call");
const adapterEvent = { type: "tool_call", toolName: "edit", toolCallId: "c", input: { path: "f", edits: [{ oldText: "＜｜deepseek_image｜＞", newText: "＜｜deepseek_image｜＞ # checked" }] } as Record<string, unknown> };
assert.equal(await adapterToolCall(adapterEvent, {}), undefined, "the adapter's tool_call handler never blocks");
assert.equal(JSON.stringify(adapterEvent.input), JSON.stringify({ path: "f", edits: [{ oldText: "<｜deepseek_image｜>", newText: "<｜deepseek_image｜> # checked" }] }), "the adapter restores an edit's file content in place");
console.log("pi adapter, requests with no image: ok");
TS

echo "-- the gateway session, through real Pi to a stub provider"
node --input-type=module <<'NODE' || section_failed "gateway session"
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor, piSessionFileForKey } from "./packages/mindstone-gateway/dist/index.js";
import { SessionManager } from "./vendor/pi/packages/coding-agent/dist/core/session-manager.js";

const RAW = ["<｜deepseek_image｜>", "<|image|>"];
const bodies = [];
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    bodies.push(body);
    if (body.includes("data:image/") && RAW.some((token) => body.includes(token))) {
      res.writeHead(500, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "Internal Server Error", type: "api_error" } }));
      return;
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const chunk = (delta, finish) => `data: ${JSON.stringify({ id: "c", object: "chat.completion.chunk", created: 0, model: "vision", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    res.write(chunk({ role: "assistant", content: "stub-ok" }, null));
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const port = server.address().port;

const root = process.env.TEMP_ROOT;
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), JSON.stringify({
  providers: {
    stub: {
      baseUrl: `http://127.0.0.1:${port}/v1`,
      api: "openai-completions",
      apiKey: "stub-key",
      models: [{ id: "vision", name: "vision", input: ["text", "image"], contextWindow: 128000, maxTokens: 1024 }],
    },
  },
}));

const usage = { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const card = 'model card: "chat_template": "{{ \'<｜deepseek_image｜>\' }} ... <|im_end|>"';
// The incident's shape: a photo earlier, then a fetched model card in a tool result.
function seed(sessionKey, withImage) {
  const sessionFile = piSessionFileForKey(sessionDir, sessionKey);
  mkdirSync(join(sessionFile, ".."), { recursive: true });
  const seeded = SessionManager.open(sessionFile, sessionDir, cwd);
  const now = Date.now();
  seeded.appendMessage({ role: "user", content: withImage ? [{ type: "text", text: "Here's a photo." }, { type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }] : [{ type: "text", text: "Look up the model." }], timestamp: now });
  seeded.appendMessage({ role: "assistant", content: [{ type: "toolCall", id: "call_1", name: "web_fetch", arguments: { url: "https://example.com/model" } }], api: "openai-completions", provider: "stub", model: "vision", usage, stopReason: "toolUse", timestamp: now + 1 });
  seeded.appendMessage({ role: "toolResult", toolCallId: "call_1", toolName: "web_fetch", content: [{ type: "text", text: card }], isError: false, timestamp: now + 2 });
  seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: "Fetched." }], api: "openai-completions", provider: "stub", model: "vision", usage, stopReason: "stop", timestamp: now + 3 });
  return sessionFile;
}
const model = { id: "stub/vision", provider: "stub", name: "vision" };
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: "vision", noExtensions: true, noSkills: true });
const ask = (sessionKey) => executor.completeChat({ agentId: "default", sessionKey, model, messages: [{ role: "system", text: "System note: <|image|> is a token." }, { role: "user", text: "Which is it, <|image|> or <|im_start|>?" }], transcriptEntries: [] });

const imageFile = seed("agent:default:main", true);
const result = await ask("agent:default:main");
const sent = bodies.at(-1);
assert.ok(sent.includes("data:image/png;base64,iVBORw0KGgo="), "the photo is still sent");
for (const token of RAW) assert.ok(!sent.includes(token), `no raw ${token} goes out`);
assert.ok(sent.includes("＜｜deepseek_image｜＞") && sent.includes("＜|image|＞"), "media tokens arrive with full-width brackets, the tool result's included");
assert.ok(sent.includes("<|im_end|>") && sent.includes("<|im_start|>"), "other control tokens are sent as they are");
assert.equal(result.text, "stub-ok", `the turn succeeded (got ${JSON.stringify(result.text)})`);
assert.ok(readFileSync(imageFile, "utf8").includes("<｜deepseek_image｜>"), "the stored session keeps the original text");
console.log("session with an image: ok");

server.close();
NODE

# A stub OpenAI-compatible provider that behaves like Ollama cloud on 2026-12-11: 500 for a raw
# <｜deepseek_image｜> anywhere in a request (deepseek-v4.1-flash:cloud, no image needed), and for an
# image plus any raw media token (2026-10-28); 200 otherwise. `reply(body)` scripts the model: a
# tool call ({ tool, args }) or text ({ text }). Every request's body and status are kept.
cat >"${TEMP_ROOT}/stub-provider.mjs" <<'STUB'
import { createServer } from "node:http";
export const RAW_DEEPSEEK = "<｜deepseek_image｜>";
const RAW_MEDIA = [RAW_DEEPSEEK, "<|image|>"];
export function rejects(raw) {
  let text = raw;
  try { text = raw + JSON.stringify(JSON.parse(raw)); } catch {}
  if (text.includes(RAW_DEEPSEEK)) return true;
  return text.includes("data:image/") && RAW_MEDIA.some((token) => text.includes(token));
}
export async function startStub(reply = () => ({ text: "stub-ok" })) {
  const calls = [];
  const server = createServer((req, res) => {
    let raw = "";
    req.on("data", (chunk) => { raw += chunk; });
    req.on("end", () => {
      let body = {};
      try { body = JSON.parse(raw); } catch {}
      if (rejects(raw)) {
        calls.push({ raw, body, status: 500 });
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ message: "Internal Server Error (ref: stub)", type: "api_error" }));
        return;
      }
      calls.push({ raw, body, status: 200 });
      const answer = reply(body) ?? { text: "stub-ok" };
      res.writeHead(200, { "content-type": "text/event-stream" });
      const chunk = (delta, finish) => `data: ${JSON.stringify({ id: "c", object: "chat.completion.chunk", created: 0, model: "m", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
      if (answer.tool) {
        res.write(chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${calls.length}`, type: "function", function: { name: answer.tool, arguments: JSON.stringify(answer.args) } }] }, null));
        res.write(chunk({}, "tool_calls"));
      } else {
        res.write(chunk({ role: "assistant", content: answer.text }, null));
        res.write(chunk({}, "stop"));
      }
      res.end("data: [DONE]\n\n");
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { port: server.address().port, calls, close: () => server.close() };
}
export const usage = { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
STUB

echo "-- a turn with no image (#549): the token in a tool result or a user message, through real Pi"
node --input-type=module <<'NODE' || section_failed "turn with no image (#549)"
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor, piSessionFileForKey } from "./packages/mindstone-gateway/dist/index.js";
import { SessionManager } from "./vendor/pi/packages/coding-agent/dist/core/session-manager.js";
const { startStub, usage, RAW_DEEPSEEK } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub();
const root = join(process.env.TEMP_ROOT, "no-image");
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${stub.port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "flash", name: "flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } }));
const model = { id: "stub/flash", provider: "stub", name: "flash" };
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: "flash", noExtensions: true, noSkills: true });
const ask = (sessionKey, text) => executor.completeChat({ agentId: "default", sessionKey, model, messages: [{ role: "user", text }], transcriptEntries: [] });

// The benchmark's shape: the agent read CHANGELOG.md, which quotes the token, in an earlier tool call.
const changelog = "- **A model's media-placeholder tokens...** contains `<｜deepseek_image｜>`. Also <|image|> and <|im_end|>.";
const sessionFile = piSessionFileForKey(sessionDir, "agent:default:changelog");
mkdirSync(join(sessionFile, ".."), { recursive: true });
const seeded = SessionManager.open(sessionFile, sessionDir, cwd);
const now = Date.now();
seeded.appendMessage({ role: "user", content: [{ type: "text", text: "What changed?" }], timestamp: now });
seeded.appendMessage({ role: "assistant", content: [{ type: "toolCall", id: "call_1", name: "bash", arguments: { command: "sed -n 1,120p CHANGELOG.md" } }], api: "openai-completions", provider: "stub", model: "flash", usage, stopReason: "toolUse", timestamp: now + 1 });
seeded.appendMessage({ role: "toolResult", toolCallId: "call_1", toolName: "bash", content: [{ type: "text", text: changelog }], isError: false, timestamp: now + 2 });
seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: "Read it." }], api: "openai-completions", provider: "stub", model: "flash", usage, stopReason: "stop", timestamp: now + 3 });

for (const [turn, question] of [[1, "Summarize it."], [2, "And the next turn?"]]) {
  const result = await ask("agent:default:changelog", question);
  const call = stub.calls.at(-1);
  assert.equal(call.status, 200, `turn ${turn} after the tool result: the provider answered ${call.status}`);
  assert.equal(result.text, "stub-ok", `turn ${turn} after the tool result succeeded (got ${JSON.stringify(result.text)})`);
  assert.ok(!call.raw.includes("data:image/"), "no image in this session");
  assert.ok(!call.raw.includes(RAW_DEEPSEEK) && call.raw.includes("＜｜deepseek_image｜＞") && call.raw.includes("＜|image|＞"), `turn ${turn}: the tool result's media tokens go out full-width`);
  assert.ok(call.raw.includes("<|im_end|>"), `turn ${turn}: other control tokens go out as they are`);
}
assert.ok(readFileSync(sessionFile, "utf8").includes(RAW_DEEPSEEK), "the stored session keeps the original text");
console.log("tool result, two turns: ok");

const userResult = await ask("agent:default:user", `The template has ${RAW_DEEPSEEK} in it. What is that?`);
const userCall = stub.calls.at(-1);
assert.equal(userCall.status, 200, `the token in the user's message: the provider answered ${userCall.status}`);
assert.equal(userResult.text, "stub-ok", `the token in the user's message: the turn succeeded (got ${JSON.stringify(userResult.text)})`);
assert.ok(userCall.raw.includes("The template has ＜｜deepseek_image｜＞ in it."), "the user's message goes out full-width");
assert.ok(readFileSync(piSessionFileForKey(sessionDir, "agent:default:user"), "utf8").includes(`The template has ${RAW_DEEPSEEK} in it.`), "the stored session keeps the user's words");
console.log("user message: ok");
stub.close();
NODE

echo "-- the edit round trip (#549): a file the agent reads and edits keeps its tokens byte for byte"
node --input-type=module <<'NODE' || section_failed "edit round trip (#549)"
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor } from "./packages/mindstone-gateway/dist/index.js";
const { startStub, RAW_DEEPSEEK } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const root = join(process.env.TEMP_ROOT, "edit");
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
const FILE = join(cwd, "template_notes.py");
const original = [
  "# Chat template notes",
  `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"`,
  'GEMMA = "<|image|>"',
  'END = "<|im_end|>"',
  'ALREADY_FULL_WIDTH = "＜｜deepseek_image｜＞"',
  "beta = 2",
  "",
].join("\n");
writeFileSync(FILE, original);

// The scripted model: read the file, then make the edit the question names, then answer.
const edits = {
  // An edit elsewhere in the file, as an agent fixing one value would make it.
  elsewhere: { oldText: "beta = 2", newText: "beta = 3" },
  // The agent adds the token itself (a raw token in its own tool-call arguments, as when it edits CHANGELOG.md).
  adds: { oldText: "beta = 3", newText: `beta = 3\nADDED = "${RAW_DEEPSEEK}"` },
};
const reply = (body) => {
  const messages = Array.isArray(body.messages) ? body.messages : [];
  const asked = messages.filter((m) => m.role === "user").map((m) => typeof m.content === "string" ? m.content : (m.content ?? []).map((p) => p.text ?? "").join("")).at(-1) ?? "";
  const lastUser = messages.map((m) => m.role).lastIndexOf("user");
  const toolResults = messages.slice(lastUser + 1).filter((m) => m.role === "tool").length;
  const edit = edits[asked];
  if (!edit) return { text: "stub-ok" };
  if (toolResults === 0) return { tool: "read", args: { path: FILE } };
  if (toolResults === 1) return { tool: "edit", args: { path: FILE, edits: [edit] } };
  return { text: `edited: ${asked}` };
};
const stub = await startStub(reply);
writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${stub.port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "flash", name: "flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } }));
const model = { id: "stub/flash", provider: "stub", name: "flash" };
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: "flash", noExtensions: true, noSkills: true, builtinTools: ["read", "edit"] });
const ask = (text) => executor.completeChat({ agentId: "default", sessionKey: "agent:default:edit", model, messages: [{ role: "user", text }], transcriptEntries: [] });

const first = await ask("elsewhere");
assert.deepEqual(stub.calls.map((call) => call.status), [200, 200, 200], "every call of the turn was answered 200");
assert.equal(first.text, "edited: elsewhere", `the turn finished (got ${JSON.stringify(first.text)})`);
const afterRead = stub.calls[1].body.messages.filter((m) => m.role === "tool").map((m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content)).join("\n");
assert.ok(afterRead.includes("＜｜deepseek_image｜＞") && afterRead.includes("＜|image|＞") && !afterRead.includes(RAW_DEEPSEEK), "the model saw the file's media tokens full-width");
const expectedFirst = original.replace("beta = 2", "beta = 3");
assert.ok(readFileSync(FILE).equals(Buffer.from(expectedFirst, "utf8")), `the file is byte for byte the original with only the edited line changed; it is now:\n${readFileSync(FILE, "utf8")}`);
console.log("edit elsewhere: ok (the tokens in the file are unchanged)");

const second = await ask("adds");
assert.deepEqual(stub.calls.slice(3).map((call) => call.status), [200, 200, 200], "every call of the second turn was answered 200");
assert.equal(second.text, "edited: adds", `the second turn finished (got ${JSON.stringify(second.text)})`);
const expectedSecond = expectedFirst.replace("beta = 3", `beta = 3\nADDED = "${RAW_DEEPSEEK}"`);
assert.ok(readFileSync(FILE).equals(Buffer.from(expectedSecond, "utf8")), `the token the agent wrote is on disk as it wrote it; the file is now:\n${readFileSync(FILE, "utf8")}`);
// That edit's arguments hold the raw token, and they stay in the session's history.
const third = await ask("next");
const next = stub.calls.at(-1);
assert.equal(next.status, 200, `the turn after the agent wrote the token: the provider answered ${next.status}`);
assert.equal(third.text, "stub-ok", "the turn after the agent wrote the token succeeded");
const editCall = next.body.messages.flatMap((m) => m.tool_calls ?? []).find((call) => call.function?.name === "edit" && call.function.arguments.includes("ADDED"));
assert.ok(editCall && JSON.parse(editCall.function.arguments).edits[0].newText === 'beta = 3\nADDED = "＜｜deepseek_image｜＞"', `the past edit's arguments go out full-width: ${editCall?.function.arguments}`);
assert.ok(readFileSync(FILE).equals(Buffer.from(expectedSecond, "utf8")), "and the file is still as the agent wrote it");
console.log("the agent writes the token: ok (on disk as written, sent full-width afterwards)");
stub.close();
NODE

# The way back (#549): the model sees a file's media tokens full-width, so it can copy that form into
# an edit or a write. Each case below runs a real gateway turn whose scripted model does exactly
# that; the file must come out with the raw tokens it had. The cases run against the gateway's
# built-in tools and against the sandbox's tools; each case's result is reported, then the section
# fails if any case did.
cat >"${TEMP_ROOT}/restore-cases.mjs" <<'CASES'
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const { PiSessionExecutor } = await import(new URL("packages/mindstone-gateway/dist/index.js", `file://${process.cwd()}/`).href);
const { startStub, RAW_DEEPSEEK } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

export const ORIGINAL = [
  "# Chat template notes",
  `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"`,
  'GEMMA = "<|image|>"',
  'END = "<|im_end|>"',
  "beta = 2",
  "",
].join("\n");
const textOf = (m) => typeof m.content === "string" ? m.content : (m.content ?? []).map((p) => p.text ?? "").join("");
// The line of the file the model saw in the read tool's result, as it saw it.
const seenLine = (body, prefix) => (body.messages.filter((m) => m.role === "tool").map(textOf).at(-1) ?? "").split("\n").find((line) => line.startsWith(prefix)) ?? "";

// env: { name, dir, read(path) -> string | undefined, reset(path, text), executorOptions, metadata() }
export async function runRestoreCases(env) {
  const FILE = `${env.dir}/template_notes.py`;
  const NEW_FILE = `${env.dir}/written.py`;
  const seen = {};
  const cases = {
    // The agent edits the token's own line, copying it from what it saw, and appends a comment.
    "token-line": {
      edit: (body) => { const line = seenLine(body, "DEEPSEEK"); seen["token-line"] = line; return { tool: "edit", args: { path: FILE, edits: [{ oldText: line, newText: `${line}  # checked` }] } }; },
      file: FILE,
      expected: ORIGINAL.replace(`DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"`, `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"  # checked`),
    },
    // The agent edits END, with the <|image|> line above it, as it saw it, for context.
    "context-line": {
      edit: (body) => { const line = seenLine(body, "GEMMA"); seen["context-line"] = line; return { tool: "edit", args: { path: FILE, edits: [{ oldText: `${line}\nEND = "<|im_end|>"`, newText: `${line}\nEND = "<|im_end|>"  # checked` }] } }; },
      file: FILE,
      expected: ORIGINAL.replace('END = "<|im_end|>"', 'END = "<|im_end|>"  # checked'),
    },
    // The agent writes a new file from what it saw.
    "write-new": {
      edit: (body) => { const a = seenLine(body, "DEEPSEEK"), b = seenLine(body, "GEMMA"); seen["write-new"] = `${a}\n${b}`; return { tool: "write", args: { path: NEW_FILE, content: `${a}\n${b}\n` } }; },
      file: NEW_FILE,
      expected: `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"\nGEMMA = "<|image|>"\n`,
    },
  };
  const reply = (body) => {
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const asked = messages.filter((m) => m.role === "user").map(textOf).at(-1) ?? "";
    const lastUser = messages.map((m) => m.role).lastIndexOf("user");
    const toolResults = messages.slice(lastUser + 1).filter((m) => m.role === "tool").length;
    const step = cases[asked];
    if (!step) return { text: "stub-ok" };
    if (toolResults === 0) return { tool: "read", args: { path: FILE } };
    if (toolResults === 1) return step.edit(body);
    return { text: `done: ${asked}` };
  };
  const stub = await startStub(reply);
  const root = join(process.env.TEMP_ROOT, `restore-${env.name}`);
  const agentDir = join(root, "pi-agent"), sessionDir = join(root, "pi-sessions"), cwd = join(root, "work");
  for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
  writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${stub.port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "flash", name: "flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } }));
  const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: "flash", noExtensions: true, noSkills: true, builtinTools: ["read", "edit", "write"], ...env.executorOptions });
  const failures = [];
  for (const [name, step] of Object.entries(cases)) {
    env.reset(FILE, ORIGINAL);
    const before = stub.calls.length;
    let text;
    try {
      text = (await executor.completeChat({ agentId: "default", sessionKey: `agent:default:restore-${name}`, model: { id: "stub/flash", provider: "stub", name: "flash" }, messages: [{ role: "user", text: name }], transcriptEntries: [], ...(env.metadata ? { metadata: env.metadata() } : {}) })).text;
    } catch (error) {
      text = `turn failed: ${error instanceof Error ? error.message : String(error)}`;
    }
    const statuses = stub.calls.slice(before).map((call) => call.status);
    const got = env.read(step.file);
    const problems = [];
    if (text !== `done: ${name}`) problems.push(`the turn ended with ${JSON.stringify(text)} (statuses ${statuses.join(",")})`);
    if (!/[＜＞]/.test(seen[name] ?? "")) problems.push(`the model didn't see the full-width form (${JSON.stringify(seen[name])}), so the case proves nothing`);
    if (got !== step.expected) problems.push(`the file is ${JSON.stringify(got)}, expected ${JSON.stringify(step.expected)}`);
    if (problems.length === 0) console.log(`${env.name}, ${name}: ok (the file has exactly the raw tokens)`);
    else { console.log(`${env.name}, ${name}: FAILED: ${problems.join("; ")}`); failures.push(name); }
  }
  stub.close();
  return failures;
}
CASES

echo "-- the way back (#549): an edit or write that copies the full-width view, the gateway's built-in tools"
node --input-type=module <<'NODE' || section_failed "the way back, built-in tools (#549)"
import { mkdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";
const { runRestoreCases } = await import(new URL(`file://${process.env.TEMP_ROOT}/restore-cases.mjs`).href);
const dir = join(process.env.TEMP_ROOT, "restore-builtin", "work");
mkdirSync(dir, { recursive: true });
const failures = await runRestoreCases({
  name: "built-in tools",
  dir,
  read: (path) => existsSync(path) ? readFileSync(path, "utf8") : undefined,
  reset: (path, text) => writeFileSync(path, text),
  executorOptions: {},
});
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- the way back (#549): the sandbox's tools (its real tool code against an in-memory sandbox API; the container isn't run)"
node --input-type=module <<'NODE' || section_failed "the way back, sandbox tools (#549)"
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { createSandboxToolDefinitions, sandboxWorkdirForSession } from "./packages/mindstone-gateway/dist/index.js";
import * as factories from "./vendor/pi/packages/coding-agent/dist/core/tools/index.js";
const { runRestoreCases } = await import(new URL(`file://${process.env.TEMP_ROOT}/restore-cases.mjs`).href);

// The sandbox exec server's file API (/v1/read, /v1/access, /v1/write, /v1/mkdir, /v1/mime), in memory.
const files = new Map();
const posts = [];
const fetchImpl = async (url, init) => {
  const path = new URL(url).pathname;
  const body = JSON.parse(init.body);
  posts.push(path);
  const json = (status, value) => new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
  if (path === "/v1/read") return files.has(body.path) ? new Response(Buffer.from(files.get(body.path), "utf8"), { status: 200 }) : json(404, { error: "not found" });
  if (path === "/v1/access") return files.has(body.path) ? json(200, {}) : json(404, { error: "not found" });
  if (path === "/v1/write") { files.set(body.path, body.content); return json(200, {}); }
  if (path === "/v1/mkdir") return json(200, {});
  if (path === "/v1/mime") return json(200, { mime: null });
  return json(404, { error: `no ${path}` });
};
const tokenFile = join(process.env.TEMP_ROOT, "sandbox.token");
writeFileSync(tokenFile, "t".repeat(40));
const sandboxKey = "agent:default:restore-sandbox";
// The sandbox's read, edit and write, given to the turn in place of the built-ins of the same names.
const tools = () => createSandboxToolDefinitions({ factories, sandbox: { url: "http://sandbox:8080", tokenFile, tools: ["read", "edit", "write"] }, sessionKey: sandboxKey, fetchImpl });
if (tools().map((tool) => tool.name).join(",") !== "read,edit,write") { console.error("FAIL: the sandbox didn't make read, edit and write"); process.exit(1); }
const failures = await runRestoreCases({
  name: "sandbox tools",
  dir: sandboxWorkdirForSession(sandboxKey),
  read: (path) => files.get(path),
  reset: (path, text) => files.set(path, text),
  executorOptions: {},
  metadata: () => ({ mindstoneDelegateTools: tools }),
});
if (!posts.includes("/v1/write") || !posts.includes("/v1/read")) { console.error(`FAIL: the turns didn't go through the sandbox's file API (${posts.join(",")})`); process.exit(1); }
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- compaction (#549): Pi's summary request of a session that holds the token"
node --input-type=module <<'NODE' || section_failed "compaction (#549)"
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor, piSessionFileForKey } from "./packages/mindstone-gateway/dist/index.js";
import { SessionManager } from "./vendor/pi/packages/coding-agent/dist/core/session-manager.js";
const { startStub, usage, RAW_DEEPSEEK } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub(() => ({ text: "## Goal\nsummary from the stub" }));
const root = join(process.env.TEMP_ROOT, "compaction");
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${stub.port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "flash", name: "flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } }));
const model = { id: "stub/flash", provider: "stub", name: "flash" };
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: "flash", noExtensions: true, noSkills: true });
const sessionKey = "agent:default:compact";
const sessionFile = piSessionFileForKey(sessionDir, sessionKey);
mkdirSync(join(sessionFile, ".."), { recursive: true });
const seeded = SessionManager.open(sessionFile, sessionDir, cwd);
let at = Date.now();
// Six rounds of about 6,000 tokens each, so Pi's default keepRecentTokens (20,000) leaves the first rounds to summarize.
for (let round = 0; round < 6; round++) {
  seeded.appendMessage({ role: "user", content: [{ type: "text", text: `Round ${round}: read the changelog.` }], timestamp: at++ });
  seeded.appendMessage({ role: "assistant", content: [{ type: "toolCall", id: `call_${round}`, name: "bash", arguments: { command: "sed -n 1,120p CHANGELOG.md" } }], api: "openai-completions", provider: "stub", model: "flash", usage, stopReason: "toolUse", timestamp: at++ });
  seeded.appendMessage({ role: "toolResult", toolCallId: `call_${round}`, toolName: "bash", content: [{ type: "text", text: `round ${round}: the template contains \`${RAW_DEEPSEEK}\` ${"filler ".repeat(6000)}` }], isError: false, timestamp: at++ });
  seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: `Read it, round ${round}.` }], api: "openai-completions", provider: "stub", model: "flash", usage, stopReason: "stop", timestamp: at++ });
}
const result = await executor.compactSession({ agentId: "default", sessionKey, model });
const summaryCalls = stub.calls;
assert.ok(summaryCalls.length >= 1, "the compaction called the provider");
assert.deepEqual(summaryCalls.map((call) => call.status), summaryCalls.map(() => 200), `every compaction call was answered 200 (got ${summaryCalls.map((call) => call.status).join(", ")})`);
assert.equal(result.reason, "pi_agent_session_compact_completed", `the compaction completed (got ${result.reason}: ${JSON.stringify(result.details?.error ?? "")})`);
assert.ok(summaryCalls.every((call) => !call.raw.includes(RAW_DEEPSEEK)) && summaryCalls.some((call) => call.raw.includes("＜｜deepseek_image｜＞")), "the summary request carries the token full-width");
assert.ok(readFileSync(sessionFile, "utf8").includes(RAW_DEEPSEEK), "the stored session keeps the original text");
console.log("compaction: ok");
stub.close();
NODE

echo "-- calls outside a session (#549): a title or summary, the memory decision and writer, the direct route"
node --input-type=module <<'NODE' || section_failed "calls outside a session (#549)"
import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiMindStoneProvider } from "./packages/mindstone-gateway/dist/index.js";
const { startStub, RAW_DEEPSEEK } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub((body) => ({ text: body.response_format ? '{"keep":"none"}' : "A title" }));
const agentDir = join(process.env.TEMP_ROOT, "one-off", "pi-agent");
mkdirSync(agentDir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${stub.port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "flash", name: "flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } }));
const provider = new PiMindStoneProvider({ projectRoot: process.cwd(), agentDir, defaultModel: "stub/flash" });
const turn = `user: what is ${RAW_DEEPSEEK} in CHANGELOG.md?`;
const check = (label) => {
  const call = stub.calls.at(-1);
  assert.equal(call.status, 200, `${label}: the provider answered ${call.status}`);
  assert.ok(!call.raw.includes(RAW_DEEPSEEK) && call.raw.includes("＜｜deepseek_image｜＞"), `${label}: the token goes out full-width`);
  return call;
};

const brief = await provider.completeBrief({ system: "Write a title.", user: turn, maxTokens: 50, timeoutMs: 10_000 });
assert.equal(brief.text, "A title", "the title call returns the model's text");
check("title or summary (completeBrief)");

const plain = await provider.completeExact({ model: "stub/flash", system: "Decide.", user: turn, maxTokens: 50, timeoutMs: 10_000 });
assert.equal(plain.structured, false);
check("memory call without a schema (completeExact)");

// The caller's response schema is like a tool definition: sent as given, a token in an enum included.
const schema = { type: "object", properties: { keep: { type: "string", enum: ["none", "<|image|>"] } }, required: ["keep"], additionalProperties: false };
const structured = await provider.completeExact({ model: "stub/flash", system: "Decide.", user: turn, maxTokens: 50, timeoutMs: 10_000, jsonSchema: { name: "decision", schema } });
assert.equal(structured.structured, true, "the structured call is reported as structured");
assert.equal(structured.text, '{"keep":"none"}', "the structured call returns the model's JSON");
const sent = check("memory call with a schema (completeExact)");
assert.equal(JSON.stringify(sent.body.response_format), JSON.stringify({ type: "json_schema", json_schema: { name: "decision", strict: true, schema } }), "the response schema is sent as given, its <|image|> enum value included");

// The direct Pi route's chat reply (no session): the token in the user's message.
const chat = await provider.completeChat({ agentId: "default", sessionKey: "agent:default:direct", model: { id: "stub/flash", provider: "stub", name: "flash" }, messages: [{ role: "user", text: turn }] });
assert.equal(chat.text, "A title", `the direct route's reply came back (got ${JSON.stringify(chat.text)})`);
check("direct route chat (completeChat)");
console.log("one-off calls: ok");
stub.close();
NODE

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "== Model control tokens smoke test FAILED: ${FAILED[*]} =="
  exit 1
fi
echo "== Model control tokens smoke test passed =="
