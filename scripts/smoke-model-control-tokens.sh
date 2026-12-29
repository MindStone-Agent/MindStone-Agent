#!/usr/bin/env bash
# Media-placeholder tokens in text no longer break model requests.
# A fetched model card or a changelog can quote a chat template (`<｜deepseek_image｜>`,
# `<|image|>`). With an image in the same request, Ollama cloud counts two image slots for one
# image and answers 500 (measured 2026-10-28). deepseek-v4.1-flash:cloud answers 500 to
# `<｜deepseek_image｜>` with no image at all (measured 2026-12-11, #549). The text stays in the
# session, so every later turn fails too. Only what was measured is rewritten: both shapes with an
# image; the `<｜…image…｜>` form with no image to a DeepSeek model; nothing otherwise. The session
# keeps the original, other control tokens, tool definitions and signed blocks are never rewritten,
# and an edit or write the agent makes from the full-width view gets back the raw form of what was
# rewritten before it runs, and nothing when nothing was.
#
# The stub providers below behave like the cloud does now: 500 for a raw `<｜deepseek_image｜>` in a
# request to deepseek-v4.1-flash, and for an image plus any raw media token; 200 otherwise. They run
# real Pi (vendor/pi must be built: npm run build:pi). Each section runs even if an earlier one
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

// The hook: a request with an image is rewritten for every model; with no image, only the DeepSeek form for a DeepSeek model; never its tool definitions.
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

echo "-- requests with no image (#549): the hook, the session guard and the Pi adapter"
npx tsx <<'TS' || section_failed "requests with no image (#549)"
import assert from "node:assert/strict";
import { neutralizeModelControlTokens, neutralizeProviderPayload as hook, neutralizeProviderPayloadReport as report, payloadCarriesImage, payloadTargetsDeepSeek, restoreFileToolArguments, restoreModelControlTokens } from "./packages/mindstone-core/src/index.ts";
import { guardPiSessionProviderPayloads } from "./packages/mindstone-gateway/src/pi-session-executor.ts";
import mindstoneAgentPiAdapter from "./packages/mindstone-pi-adapter/src/index.ts";

// #549: deepseek-v4.1-flash:cloud answers 500 to <｜deepseek_image｜> with no image (2026-12-11);
// <|image|> passes there, and other models accept both. Only what was measured is rewritten.
const text = "the template uses <|image|> and <｜deepseek_image｜>, then <|im_end|>";
// (a) No image, not a DeepSeek model: the request goes out exactly as given, the same object.
for (const model of ["claude-sonnet-4-5", "gpt-5.1", "glm-5.3-flash:cloud", "qwen3-vl"]) {
  const request = { model, system: "<|image|>", messages: [{ role: "user", content: text }] };
  assert.equal(hook(request), request, `no image, ${model}: sent as given`);
  assert.equal(report(request).scope, "none");
}
const noModel = { messages: [{ role: "user", content: text }] };
assert.equal(hook(noModel), noModel, "no image and no model named: sent as given");
// (b) No image, a DeepSeek model: only the full-width-bar form is rewritten; <|image|> is not.
const ds = { model: "deepseek-v4.1-flash:cloud", system: "<|image|> <｜deepseek_image｜>", messages: [{ role: "user", content: text }] };
assert.ok(!payloadCarriesImage(ds), "this request carries no image");
const dsOut = report(ds);
assert.equal(dsOut.scope, "deepseek", "the DeepSeek form was rewritten");
assert.equal(JSON.stringify(dsOut.payload), JSON.stringify({ model: "deepseek-v4.1-flash:cloud", system: "<|image|> ＜｜deepseek_image｜＞", messages: [{ role: "user", content: "the template uses <|image|> and ＜｜deepseek_image｜＞, then <|im_end|>" }] }), "no image, DeepSeek: <｜deepseek_image｜> rewritten, <|image|> and <|im_end|> sent as they are");
assert.equal(ds.messages[0].content, text, "the input is not modified");
// The model id is read from each provider's field (Bedrock: modelId), else from the model Pi hands the hook.
assert.ok(payloadTargetsDeepSeek({ modelId: "us.deepseek.r1-v1:0" }), "Bedrock's modelId");
assert.ok(payloadTargetsDeepSeek({ messages: [] }, { id: "deepseek-v4-pro:cloud" }), "Pi's model argument");
assert.ok(payloadTargetsDeepSeek({ model: "accounts/fireworks/models/DeepSeek-V3" }), "any case, any host");
assert.ok(!payloadTargetsDeepSeek({ model: "glm-5.3" }, { id: "kimi-k2" }));
assert.equal(report({ model: "deepseek-v4-pro", messages: [{ role: "user", content: "<|image|> only" }] }).scope, "none", "a DeepSeek request with only the ASCII form changes nothing");
// The shapes #549 measured, to a DeepSeek model: a tool result with a tool defined, and a past tool
// call's arguments. Tool definitions stay as given (the enum survives); signed blocks byte-identical.
const dsTools = {
  model: "deepseek-v4.1-flash:cloud",
  tools: [{ type: "function", function: { name: "pick", description: "picks <｜deepseek_image｜>", parameters: { type: "object", properties: { k: { type: "string", enum: ["<｜deepseek_image｜>", "<|image|>"] } } } } }],
  messages: [
    { role: "user", content: "read the changelog" },
    { role: "assistant", content: null, tool_calls: [{ id: "c1", type: "function", function: { name: "edit", arguments: JSON.stringify({ path: "CHANGELOG.md", edits: [{ oldText: "a", newText: "a <｜deepseek_image｜>" }] }) } }] },
    { role: "tool", tool_call_id: "c1", content: "CHANGELOG.md: contains `<｜deepseek_image｜>` and <|image|>" },
    { role: "assistant", content: [{ type: "thinking", thinking: "it said <｜deepseek_image｜>", signature: "SIG" }] },
  ],
};
const dsToolsOut = hook(dsTools) as typeof dsTools;
assert.equal(JSON.stringify(dsToolsOut.tools), JSON.stringify(dsTools.tools), "tool definitions are not rewritten (the enum survives)");
assert.equal(dsToolsOut.messages[2].content, "CHANGELOG.md: contains `＜｜deepseek_image｜＞` and <|image|>", "the tool result's DeepSeek form is rewritten, <|image|> isn't");
assert.ok(JSON.stringify(dsToolsOut).includes("a ＜｜deepseek_image｜＞") && !JSON.stringify(dsToolsOut.messages[1]).includes("<｜deepseek_image｜>"), "a past tool call's arguments are rewritten");
assert.equal(JSON.stringify(dsToolsOut.messages[3]), JSON.stringify(dsTools.messages[3]), "a signed block is byte-identical");
// With an image: both shapes, any model, as before #549.
const withImage = { model: "claude-sonnet-4-5", messages: [{ role: "user", content: [{ type: "text", text }, { type: "image_url", image_url: { url: "data:image/png;base64,AAAA" } }] }] };
const imageOut = report(withImage);
assert.equal(imageOut.scope, "all");
assert.ok(JSON.stringify(imageOut.payload).includes("＜|image|＞ and ＜｜deepseek_image｜＞, then <|im_end|>"), "with an image: both shapes rewritten");
const imageNoToken = { model: "x", messages: [{ role: "user", content: [{ type: "text", text: "hi" }, { type: "image_url", image_url: { url: "data:image/png;base64,AAAA" } }] }] };
assert.equal(report(imageNoToken).scope, "none", "an image request with no token reports nothing rewritten");
console.log("hook, requests with no image: ok");

// Pi's compaction and branch summaries call the agent's stream function without onPayload. The guard
// gives those calls the same rule; a turn's call, which brings the session's own hook, keeps it: the hook passed on
// runs that hook and sends what it returns (the guard reads the call's output limit there, #755).
const seen: Array<Record<string, unknown> | undefined> = [];
const streaming = { agent: { onPayload: undefined, streamFunction: (_model: unknown, _context: unknown, options?: Record<string, unknown>) => { seen.push(options); return "stream"; } } } as { agent: { onPayload?: unknown; streamFunction: (model: unknown, context: unknown, options?: Record<string, unknown>) => unknown } };
guardPiSessionProviderPayloads(streaming as never);
assert.equal(streaming.agent.streamFunction({}, {}, { maxTokens: 5 }), "stream", "the stream function's result is returned");
const summaryHook = seen[0]?.onPayload as ((payload: unknown, model?: unknown) => unknown) | undefined;
assert.equal(seen[0]?.maxTokens, 5, "the caller's options are kept");
assert.equal(typeof summaryHook, "function", "a call without onPayload (compaction) is given one");
assert.equal(JSON.stringify(summaryHook!({ messages: [{ role: "user", content: "<｜deepseek_image｜> <|image|>" }] }, { id: "deepseek-v4.1-flash:cloud" })), JSON.stringify({ messages: [{ role: "user", content: "＜｜deepseek_image｜＞ <|image|>" }] }), "it rewrites the DeepSeek form for a DeepSeek model (Pi's model argument)");
const summaryOther = { messages: [{ role: "user", content: "<｜deepseek_image｜> <|image|>" }] };
assert.equal(summaryHook!(summaryOther, { id: "claude-sonnet-4-5" }), summaryOther, "and nothing for another model");
const ownHook = () => "own";
streaming.agent.streamFunction({}, {}, { onPayload: ownHook, maxTokens: 7 });
const turnHook = seen[1]?.onPayload as ((payload: unknown, model?: unknown) => unknown) | undefined;
assert.equal(seen[1]?.maxTokens, 7, "a turn call's options are kept");
assert.equal(await turnHook!({ messages: [{ role: "user", content: "<|image|>" }] }, { id: "deepseek-v4.1-flash:cloud" }), "own", "a call that brings its own onPayload (a turn) keeps it: its hook runs and what it returns is sent");
streaming.agent.streamFunction({}, {});
assert.equal(typeof seen[2]?.onPayload, "function", "a call with no options at all is given one too");
console.log("session guard, compaction path: ok");

// The way back: restore undoes the rewrite for the same scope and names, and only those.
const mixed = "a <｜deepseek_image｜> b <|image|> c <|IMAGE_PAD|> d <|im_end|> e";
assert.equal(restoreModelControlTokens(neutralizeModelControlTokens(mixed, "all"), "all"), mixed, "restore undoes neutralize (all)");
assert.equal(restoreModelControlTokens(neutralizeModelControlTokens(mixed, "deepseek"), "deepseek"), mixed, "restore undoes neutralize (deepseek)");
assert.equal(neutralizeModelControlTokens(mixed, "deepseek"), "a ＜｜deepseek_image｜＞ b <|image|> c <|IMAGE_PAD|> d <|im_end|> e", "the deepseek scope rewrites only the full-width-bar form");
assert.equal(restoreModelControlTokens("＜｜deepseek_image｜＞ ＜|vision_start|＞ ＜|im_end|＞ ＜｜tool▁calls▁begin｜＞ ＜b＞", "all"), "<｜deepseek_image｜> <|vision_start|> ＜|im_end|＞ ＜｜tool▁calls▁begin｜＞ ＜b＞", "only media-placeholder names are restored");
assert.equal(restoreModelControlTokens("＜｜deepseek_image｜＞ ＜|image|＞", "deepseek"), "<｜deepseek_image｜> ＜|image|＞", "the deepseek scope never restores the ASCII form");
assert.equal(restoreModelControlTokens("＜｜deepseek_image｜＞", "none"), "＜｜deepseek_image｜＞");
// restoreFileToolArguments: edit's and write's file content, in place, for the scope given; nothing else.
const editArgs = { path: "a/＜|image|＞.txt", edits: [{ oldText: "x ＜｜deepseek_image｜＞", newText: "y ＜|image|＞" }], oldText: "＜|img|＞", newText: "＜|video|＞" };
restoreFileToolArguments("edit", editArgs, "all");
assert.equal(JSON.stringify(editArgs), JSON.stringify({ path: "a/＜|image|＞.txt", edits: [{ oldText: "x <｜deepseek_image｜>", newText: "y <|image|>" }], oldText: "<|img|>", newText: "<|video|>" }), "edit (all): edits[] and the single form restored, the path left alone");
const dsEdit = { path: "f", edits: [{ oldText: "＜｜deepseek_image｜＞ ＜|image|＞", newText: "＜｜deepseek_image｜＞ ＜|image|＞ x" }] };
restoreFileToolArguments("edit", dsEdit, "deepseek");
assert.equal(JSON.stringify(dsEdit.edits), JSON.stringify([{ oldText: "<｜deepseek_image｜> ＜|image|＞", newText: "<｜deepseek_image｜> ＜|image|＞ x" }]), "edit (deepseek): only the DeepSeek form restored");
const writeArgs = { path: "w.py", content: "T = '＜｜deepseek_image｜＞'" };
restoreFileToolArguments("write", writeArgs, "deepseek");
assert.equal(writeArgs.content, "T = '<｜deepseek_image｜>'", "write: content restored");
const untouched = { path: "w.py", content: "T = '＜｜deepseek_image｜＞ ＜|image|＞'" };
restoreFileToolArguments("write", untouched, "none");
assert.equal(untouched.content, "T = '＜｜deepseek_image｜＞ ＜|image|＞'", "nothing rewritten, nothing restored");
const otherArgs = { command: "echo '＜|image|＞'", content: "＜|image|＞" };
restoreFileToolArguments("bash", otherArgs, "all");
assert.equal(otherArgs.content, "＜|image|＞", "another tool's arguments (bash) are left alone");
restoreFileToolArguments("edit", null, "all");
restoreFileToolArguments("write", "not an object", "all");

// The session guard restores what the latest turn request rewrote, before the session's own tool
// hook (extensions' tool_call) runs, and nothing when that request rewrote nothing.
let hookSaw: unknown;
const tooling = { agent: { onPayload: undefined, beforeToolCall: async (context: { args: { content: string } }) => { hookSaw = context.args.content; return { block: false }; } } } as never as { agent: { onPayload: (payload: unknown, model: unknown) => Promise<unknown>; beforeToolCall: (context: unknown, signal?: AbortSignal) => Promise<unknown> } };
guardPiSessionProviderPayloads(tooling as never);
const fresh = () => ({ toolCall: { name: "write" }, args: { path: "w", content: "＜｜deepseek_image｜＞ ＜|image|＞" } });
const before = fresh();
await tooling.agent.beforeToolCall(before);
assert.equal(before.args.content, "＜｜deepseek_image｜＞ ＜|image|＞", "before any rewrite, nothing is restored");
await tooling.agent.onPayload({ model: "deepseek-v4.1-flash:cloud", messages: [{ role: "user", content: "<｜deepseek_image｜>" }] }, { id: "deepseek-v4.1-flash:cloud" });
const afterDs = fresh();
assert.deepEqual(await tooling.agent.beforeToolCall(afterDs), { block: false }, "the prior hook's answer is returned");
assert.equal(afterDs.args.content, "<｜deepseek_image｜> ＜|image|＞", "after a DeepSeek-form rewrite: only that form restored");
assert.equal(hookSaw, "<｜deepseek_image｜> ＜|image|＞", "the prior hook sees the restored arguments");
await tooling.agent.onPayload({ model: "claude-sonnet-4-5", messages: [{ role: "user", content: "<｜deepseek_image｜> <|image|>" }] }, { id: "claude-sonnet-4-5" });
const afterOther = fresh();
await tooling.agent.beforeToolCall(afterOther);
assert.equal(afterOther.args.content, "＜｜deepseek_image｜＞ ＜|image|＞", "after a request sent as given: nothing restored");
await tooling.agent.onPayload(withImage, { id: "claude-sonnet-4-5" });
const afterImage = fresh();
await tooling.agent.beforeToolCall(afterImage);
assert.equal(afterImage.args.content, "<｜deepseek_image｜> <|image|>", "after an image-path rewrite: both forms restored");
console.log("the way back, helpers and session guard: ok");

// The Pi adapter: the same rule.
const handlers = new Map<string, (event: never, ctx: unknown) => unknown>();
mindstoneAgentPiAdapter({ on: (event: string, handler: never) => { handlers.set(event, handler); }, registerTool: () => undefined, registerCommand: () => undefined } as never);
const adapterHook = handlers.get("before_provider_request") as ((event: { payload: unknown }, ctx: unknown) => unknown) | undefined;
const adapterToolCall = handlers.get("tool_call") as ((event: { type: string; toolName: string; toolCallId: string; input: Record<string, unknown> }, ctx: unknown) => unknown) | undefined;
assert.ok(adapterHook && adapterToolCall, "the adapter registers before_provider_request and tool_call");
const adapterEdit = () => ({ type: "tool_call", toolName: "edit", toolCallId: "c", input: { path: "f", edits: [{ oldText: "＜｜deepseek_image｜＞ ＜|image|＞", newText: "＜｜deepseek_image｜＞ # checked" }] } as Record<string, unknown> });
const otherRequest = { model: "gpt-5.1", messages: [{ role: "user", content: text }] };
assert.equal(await adapterHook({ payload: otherRequest }, { model: { id: "gpt-5.1" } }), otherRequest, "the adapter sends a no-image request to another model as given");
const e1 = adapterEdit();
assert.equal(await adapterToolCall(e1, {}), undefined, "the adapter's tool_call handler never blocks");
assert.equal(JSON.stringify(e1.input), JSON.stringify(adapterEdit().input), "and restores nothing after a request sent as given");
assert.equal(JSON.stringify(await adapterHook({ payload: { messages: [{ role: "user", content: text }] } }, { model: { id: "deepseek-v4.1-flash:cloud" } })), JSON.stringify({ messages: [{ role: "user", content: "the template uses <|image|> and ＜｜deepseek_image｜＞, then <|im_end|>" }] }), "the adapter rewrites the DeepSeek form for a DeepSeek model (ctx.model)");
const e2 = adapterEdit();
await adapterToolCall(e2, {});
assert.equal(JSON.stringify(e2.input), JSON.stringify({ path: "f", edits: [{ oldText: "<｜deepseek_image｜> ＜|image|＞", newText: "<｜deepseek_image｜> # checked" }] }), "then restores only the DeepSeek form");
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
# <｜deepseek_image｜> anywhere in a request to deepseek-v4.1-flash (no image needed), and for an
# image plus any raw media token to any model (2026-10-28); 200 otherwise. `reply(body)` scripts the model: a
# tool call ({ tool, args }) or text ({ text }). Every request's body and status are kept.
cat >"${TEMP_ROOT}/stub-provider.mjs" <<'STUB'
import { createServer } from "node:http";
export const RAW_DEEPSEEK = "<｜deepseek_image｜>";
const RAW_MEDIA = [RAW_DEEPSEEK, "<|image|>"];
// deepseek-v4.1-flash rejects the raw DeepSeek token with or without an image; any model rejects an
// image plus a raw media token; other models accept raw tokens with no image (all measured).
export function rejects(raw, body) {
  let text = raw;
  try { text = raw + JSON.stringify(JSON.parse(raw)); } catch {}
  if (/deepseek-v4\.1-flash/i.test(String(body?.model ?? "")) && text.includes(RAW_DEEPSEEK)) return true;
  return text.includes("data:image/") && RAW_MEDIA.some((token) => text.includes(token));
}
// The stub's models: a DeepSeek model, a model that isn't (accepts raw tokens), and one that reads images.
export const DS = { id: "stub/deepseek-v4.1-flash", provider: "stub", name: "deepseek-v4.1-flash" };
export const OTHER = { id: "stub/glm-5.3-flash", provider: "stub", name: "glm-5.3-flash" };
export const VISION = { id: "stub/vision", provider: "stub", name: "vision" };
export function modelsJson(port) {
  return JSON.stringify({ providers: { stub: { baseUrl: `http://127.0.0.1:${port}/v1`, api: "openai-completions", apiKey: "stub-key", models: [
    { id: "deepseek-v4.1-flash", name: "deepseek-v4.1-flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 },
    { id: "glm-5.3-flash", name: "glm-5.3-flash", input: ["text"], contextWindow: 128000, maxTokens: 1024 },
    { id: "vision", name: "vision", input: ["text", "image"], contextWindow: 128000, maxTokens: 1024 },
  ] } } });
}
export async function startStub(reply = () => ({ text: "stub-ok" })) {
  const calls = [];
  const server = createServer((req, res) => {
    let raw = "";
    req.on("data", (chunk) => { raw += chunk; });
    req.on("end", () => {
      let body = {};
      try { body = JSON.parse(raw); } catch {}
      if (rejects(raw, body)) {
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
const { startStub, usage, RAW_DEEPSEEK, DS, OTHER, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub();
const root = join(process.env.TEMP_ROOT, "no-image");
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: DS.name, noExtensions: true, noSkills: true });
const ask = (sessionKey, model, text) => executor.completeChat({ agentId: "default", sessionKey, model, messages: [{ role: "user", text }], transcriptEntries: [] });

// The benchmark's shape: the agent read CHANGELOG.md, which quotes the token, in an earlier tool call.
const changelog = "- **A model's media-placeholder tokens...** contains `<｜deepseek_image｜>`. Also <|image|> and <|im_end|>.";
function seed(sessionKey, model) {
  const sessionFile = piSessionFileForKey(sessionDir, sessionKey);
  mkdirSync(join(sessionFile, ".."), { recursive: true });
  const seeded = SessionManager.open(sessionFile, sessionDir, cwd);
  const now = Date.now();
  seeded.appendMessage({ role: "user", content: [{ type: "text", text: "What changed?" }], timestamp: now });
  seeded.appendMessage({ role: "assistant", content: [{ type: "toolCall", id: "call_1", name: "bash", arguments: { command: "sed -n 1,120p CHANGELOG.md" } }], api: "openai-completions", provider: "stub", model: model.name, usage, stopReason: "toolUse", timestamp: now + 1 });
  seeded.appendMessage({ role: "toolResult", toolCallId: "call_1", toolName: "bash", content: [{ type: "text", text: changelog }], isError: false, timestamp: now + 2 });
  seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: "Read it." }], api: "openai-completions", provider: "stub", model: model.name, usage, stopReason: "stop", timestamp: now + 3 });
  return sessionFile;
}

// (f) A DeepSeek model: the DeepSeek form goes out full-width, so the provider that rejects the raw
// token answers 200, turn after turn. (b) <|image|> goes out as it is.
const sessionFile = seed("agent:default:changelog", DS);
for (const [turn, question] of [[1, "Summarize it."], [2, "And the next turn?"]]) {
  const result = await ask("agent:default:changelog", DS, question);
  const call = stub.calls.at(-1);
  assert.equal(call.body.model, "deepseek-v4.1-flash", "the request went to the DeepSeek model");
  assert.equal(call.status, 200, `DeepSeek, turn ${turn} after the tool result: the provider answered ${call.status}`);
  assert.equal(result.text, "stub-ok", `DeepSeek, turn ${turn} after the tool result succeeded (got ${JSON.stringify(result.text)})`);
  assert.ok(!call.raw.includes("data:image/"), "no image in this session");
  assert.ok(!call.raw.includes(RAW_DEEPSEEK) && call.raw.includes("＜｜deepseek_image｜＞"), `DeepSeek, turn ${turn}: the tool result's <｜deepseek_image｜> goes out full-width`);
  assert.ok(call.raw.includes("Also <|image|> and <|im_end|>.") && !call.raw.includes("＜|image|＞"), `DeepSeek, turn ${turn}: <|image|> and <|im_end|> go out as they are`);
}
assert.ok(readFileSync(sessionFile, "utf8").includes(RAW_DEEPSEEK), "the stored session keeps the original text");
console.log("DeepSeek model, tool result, two turns: ok");

const userResult = await ask("agent:default:user", DS, `The template has ${RAW_DEEPSEEK} in it. What is that?`);
const userCall = stub.calls.at(-1);
assert.equal(userCall.status, 200, `DeepSeek, the token in the user's message: the provider answered ${userCall.status}`);
assert.equal(userResult.text, "stub-ok", `the token in the user's message: the turn succeeded (got ${JSON.stringify(userResult.text)})`);
assert.ok(userCall.raw.includes("The template has ＜｜deepseek_image｜＞ in it."), "the user's message goes out full-width");
assert.ok(readFileSync(piSessionFileForKey(sessionDir, "agent:default:user"), "utf8").includes(`The template has ${RAW_DEEPSEEK} in it.`), "the stored session keeps the user's words");
console.log("DeepSeek model, user message: ok");

// (a) Another model, no image: the request goes out with the text exactly as stored.
seed("agent:default:other", OTHER);
const otherResult = await ask("agent:default:other", OTHER, `And ${RAW_DEEPSEEK} here?`);
const otherCall = stub.calls.at(-1);
assert.equal(otherCall.body.model, "glm-5.3-flash", "the request went to the other model");
assert.equal(otherCall.status, 200, `another model: the provider answered ${otherCall.status}`);
assert.equal(otherResult.text, "stub-ok");
assert.ok(otherCall.raw.includes("contains `<｜deepseek_image｜>`. Also <|image|> and <|im_end|>.") && otherCall.raw.includes(`And ${RAW_DEEPSEEK} here?`) && !otherCall.raw.includes("＜"), "another model, no image: every token goes out as it is");
console.log("another model, no image: ok (sent as given)");
stub.close();
NODE

echo "-- the edit round trip (#549): a file the agent reads and edits keeps its tokens byte for byte"
node --input-type=module <<'NODE' || section_failed "edit round trip (#549)"
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor } from "./packages/mindstone-gateway/dist/index.js";
const { startStub, RAW_DEEPSEEK, DS, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

// A DeepSeek-model session, where the DeepSeek form is rewritten.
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
writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: DS.name, noExtensions: true, noSkills: true, builtinTools: ["read", "edit"] });
const ask = (text) => executor.completeChat({ agentId: "default", sessionKey: "agent:default:edit", model: DS, messages: [{ role: "user", text }], transcriptEntries: [] });

const first = await ask("elsewhere");
assert.deepEqual(stub.calls.map((call) => call.status), [200, 200, 200], "every call of the turn was answered 200");
assert.equal(first.text, "edited: elsewhere", `the turn finished (got ${JSON.stringify(first.text)})`);
const afterRead = stub.calls[1].body.messages.filter((m) => m.role === "tool").map((m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content)).join("\n");
assert.ok(afterRead.includes("＜｜deepseek_image｜＞") && !afterRead.includes(RAW_DEEPSEEK) && afterRead.includes('GEMMA = "<|image|>"'), "the model saw the file's DeepSeek token full-width and <|image|> as it is");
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

# The way back (#549): the model sees what a request rewrote in full-width form, so it can copy that
# into an edit or a write. Each case below runs a real gateway turn whose scripted model does exactly
# that; the file must come out with the raw tokens it had. The cases run on a DeepSeek model with no
# image (the DeepSeek form is rewritten), through the gateway's built-in tools and through the
# sandbox's tools, and on another model in a session with an image (both forms are rewritten). Each
# case's result is reported, then the section fails if any case did.
cat >"${TEMP_ROOT}/restore-cases.mjs" <<'CASES'
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const { PiSessionExecutor, piSessionFileForKey } = await import(new URL("packages/mindstone-gateway/dist/index.js", `file://${process.cwd()}/`).href);
const { SessionManager } = await import(new URL("vendor/pi/packages/coding-agent/dist/core/session-manager.js", `file://${process.cwd()}/`).href);
const { startStub, usage, RAW_DEEPSEEK, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

export const ORIGINAL = [
  "# Chat template notes",
  `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"`,
  'VISION = "<｜vision_pad｜>"',
  'GEMMA = "<|image|>"',
  'END = "<|im_end|>"',
  `STEP = "${RAW_DEEPSEEK}"  # step ①`,
  "beta = 2",
  "",
].join("\n");
const textOf = (m) => typeof m.content === "string" ? m.content : (m.content ?? []).map((p) => p.text ?? "").join("");
// The line of the file the model saw in the read tool's result, as it saw it.
const seenLine = (body, prefix) => (body.messages.filter((m) => m.role === "tool").map(textOf).at(-1) ?? "").split("\n").find((line) => line.startsWith(prefix)) ?? "";
const FULL = /[＜＞]/;

// env: { name, dir, model, read(path), reset(path, text), executorOptions?, metadata?(), image? (seed an
// image first; both forms are then rewritten) }
export async function runRestoreCases(env) {
  const FILE = `${env.dir}/template_notes.py`;
  const NEW_FILE = `${env.dir}/written.py`;
  const seen = {};
  const cases = {
    // The agent edits the token's own line, copying it from what it saw, and appends a comment.
    "token-line": {
      edit: (body) => { const line = seenLine(body, "DEEPSEEK"); seen["token-line"] = [line]; return { tool: "edit", args: { path: FILE, edits: [{ oldText: line, newText: `${line}  # checked` }] } }; },
      file: FILE,
      expected: ORIGINAL.replace(`DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"`, `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"  # checked`),
    },
    // The agent edits END, with the two lines above it, as it saw them, for context.
    "context-line": {
      edit: (body) => { const v = seenLine(body, "VISION"), g = seenLine(body, "GEMMA"); seen["context-line"] = env.image ? [v, g] : [v]; return { tool: "edit", args: { path: FILE, edits: [{ oldText: `${v}\n${g}\nEND = "<|im_end|>"`, newText: `${v}\n${g}\nEND = "<|im_end|>"  # checked` }] } }; },
      file: FILE,
      expected: ORIGINAL.replace('END = "<|im_end|>"', 'END = "<|im_end|>"  # checked'),
    },
    // The agent writes a new file from what it saw.
    "write-new": {
      edit: (body) => { const a = seenLine(body, "DEEPSEEK"), b = seenLine(body, "GEMMA"); seen["write-new"] = env.image ? [a, b] : [a]; return { tool: "write", args: { path: NEW_FILE, content: `${a}\n${b}\n` } }; },
      file: NEW_FILE,
      expected: `DEEPSEEK = "{{ '${RAW_DEEPSEEK}' }}"\nGEMMA = "<|image|>"\n`,
    },
    // The old text covers only part of the line, and the rest of the line holds text NFKC changes (①).
    // Only an old text matched exactly keeps that rest as it is: without the old text's restore, Pi's
    // fuzzy match rewrites the whole line from its normalized form and ① becomes 1.
    "unmatched-part": {
      edit: (body) => { const line = seenLine(body, "STEP"); seen["unmatched-part"] = [line]; const head = line.slice(0, line.indexOf('"', line.indexOf('"') + 1) + 1); return { tool: "edit", args: { path: FILE, edits: [{ oldText: head, newText: `${head}, None` }] } }; },
      file: FILE,
      expected: ORIGINAL.replace(`STEP = "${RAW_DEEPSEEK}"  # step ①`, `STEP = "${RAW_DEEPSEEK}", None  # step ①`),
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
  const root = join(process.env.TEMP_ROOT, `restore-${env.name.replace(/\W+/g, "-")}`);
  const agentDir = join(root, "pi-agent"), sessionDir = join(root, "pi-sessions"), cwd = join(root, "work");
  for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
  writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
  const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: env.model.name, noExtensions: true, noSkills: true, builtinTools: ["read", "edit", "write"], ...env.executorOptions });
  const failures = [];
  for (const [name, step] of Object.entries(cases)) {
    env.reset(FILE, ORIGINAL);
    const sessionKey = `agent:default:restore-${name}`;
    if (env.image) {
      const seeded = SessionManager.open(piSessionFileForKey(sessionDir, sessionKey), sessionDir, cwd);
      seeded.appendMessage({ role: "user", content: [{ type: "text", text: "Here's a photo." }, { type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }], timestamp: Date.now() });
      seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: "Seen." }], api: "openai-completions", provider: "stub", model: env.model.name, usage, stopReason: "stop", timestamp: Date.now() + 1 });
    }
    const before = stub.calls.length;
    let text;
    try {
      text = (await executor.completeChat({ agentId: "default", sessionKey, model: env.model, messages: [{ role: "user", text: name }], transcriptEntries: [], ...(env.metadata ? { metadata: env.metadata() } : {}) })).text;
    } catch (error) {
      text = `turn failed: ${error instanceof Error ? error.message : String(error)}`;
    }
    const calls = stub.calls.slice(before);
    const got = env.read(step.file);
    const problems = [];
    if (text !== `done: ${name}`) problems.push(`the turn ended with ${JSON.stringify(text)} (statuses ${calls.map((call) => call.status).join(",")})`);
    if (env.image && !calls.some((call) => call.raw.includes("data:image/"))) problems.push("the image wasn't in the requests");
    for (const line of seen[name] ?? [undefined]) if (!FULL.test(line ?? "")) problems.push(`the model didn't see ${JSON.stringify(line)} full-width, so the case proves nothing`);
    if (got !== step.expected) problems.push(`the file is ${JSON.stringify(got)}, expected ${JSON.stringify(step.expected)}`);
    if (problems.length === 0) console.log(`${env.name}, ${name}: ok (the file has exactly the raw tokens)`);
    else { console.log(`${env.name}, ${name}: FAILED: ${problems.join("; ")}`); failures.push(name); }
  }
  stub.close();
  return failures;
}
CASES

echo "-- the way back (#549): an edit or write that copies the full-width view, a DeepSeek model, the gateway's built-in tools"
node --input-type=module <<'NODE' || section_failed "the way back, built-in tools (#549)"
import { mkdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";
const { runRestoreCases } = await import(new URL(`file://${process.env.TEMP_ROOT}/restore-cases.mjs`).href);
const { DS } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);
const dir = join(process.env.TEMP_ROOT, "restore-builtin", "work");
mkdirSync(dir, { recursive: true });
const failures = await runRestoreCases({
  name: "DeepSeek, built-in tools",
  dir,
  model: DS,
  read: (path) => existsSync(path) ? readFileSync(path, "utf8") : undefined,
  reset: (path, text) => writeFileSync(path, text),
});
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- the way back (#549): a DeepSeek model, the sandbox's tools (their real tool code against an in-memory sandbox API; the container isn't run)"
node --input-type=module <<'NODE' || section_failed "the way back, sandbox tools (#549)"
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { createSandboxToolDefinitions, sandboxWorkdirForSession } from "./packages/mindstone-gateway/dist/index.js";
import * as factories from "./vendor/pi/packages/coding-agent/dist/core/tools/index.js";
const { runRestoreCases } = await import(new URL(`file://${process.env.TEMP_ROOT}/restore-cases.mjs`).href);
const { DS } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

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
  name: "DeepSeek, sandbox tools",
  dir: sandboxWorkdirForSession(sandboxKey),
  model: DS,
  read: (path) => files.get(path),
  reset: (path, text) => files.set(path, text),
  metadata: () => ({ mindstoneDelegateTools: tools }),
});
if (!posts.includes("/v1/write") || !posts.includes("/v1/read")) { console.error(`FAIL: the turns didn't go through the sandbox's file API (${posts.join(",")})`); process.exit(1); }
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- the way back (#549): another model in a session with an image (both forms rewritten and restored)"
node --input-type=module <<'NODE' || section_failed "the way back, image session (#549)"
import { mkdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";
const { runRestoreCases } = await import(new URL(`file://${process.env.TEMP_ROOT}/restore-cases.mjs`).href);
const { VISION } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);
const dir = join(process.env.TEMP_ROOT, "restore-image", "work");
mkdirSync(dir, { recursive: true });
const failures = await runRestoreCases({
  name: "image session, built-in tools",
  dir,
  model: VISION,
  image: true,
  read: (path) => existsSync(path) ? readFileSync(path, "utf8") : undefined,
  reset: (path, text) => writeFileSync(path, text),
});
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- nothing rewritten, nothing restored (#549): another model, no image, edits and bash keep files byte for byte"
node --input-type=module <<'NODE' || section_failed "nothing rewritten, nothing restored (#549)"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor } from "./packages/mindstone-gateway/dist/index.js";
const { startStub, RAW_DEEPSEEK, OTHER, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const root = join(process.env.TEMP_ROOT, "as-given");
const agentDir = join(root, "pi-agent"), sessionDir = join(root, "pi-sessions"), cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
// (c) The review's probe: a test file that truly holds the full-width forms, as this repo's own do.
const TEST_FILE = join(cwd, "tokens.test.ts");
const testOriginal = 'assert.equal(n("<|image|>"), "＜|image|＞");\nassert.equal(n("<｜deepseek_image｜>"), "＜｜deepseek_image｜＞");\n';
// (d) A file with raw tokens that the agent rewrites with a shell command.
const BASH_FILE = join(cwd, "template.py");
const bashOriginal = `GEMMA = "<|image|>"\nDEEPSEEK = "${RAW_DEEPSEEK}"\n`;
const textOf = (m) => typeof m.content === "string" ? m.content : (m.content ?? []).map((p) => p.text ?? "").join("");
const seenLines = (body) => (body.messages.filter((m) => m.role === "tool").map(textOf).at(-1) ?? "").split("\n").filter((line) => /^(assert|GEMMA|DEEPSEEK)/.test(line));
const seen = {};
const plans = {
  // The model renames n, with each line copied from its view as the old text.
  rename: { file: TEST_FILE, act: (body) => { const lines = seenLines(body); seen.rename = lines; return { tool: "edit", args: { path: TEST_FILE, edits: lines.map((line) => ({ oldText: line, newText: line.replace("n(", "neutralize(") })) } }; } },
  // The model writes the file back with bash, from its view, adding a comment to the last line.
  bash: { file: BASH_FILE, act: (body) => { const lines = seenLines(body); seen.bash = lines; return { tool: "bash", args: { command: `printf '%s\\n' ${lines.map((line, i) => `'${i === lines.length - 1 ? `${line} # rewritten` : line}'`).join(" ")} > ${BASH_FILE}` } }; } },
};
const reply = (body) => {
  const messages = Array.isArray(body.messages) ? body.messages : [];
  const asked = messages.filter((m) => m.role === "user").map(textOf).at(-1) ?? "";
  const lastUser = messages.map((m) => m.role).lastIndexOf("user");
  const toolResults = messages.slice(lastUser + 1).filter((m) => m.role === "tool").length;
  const plan = plans[asked];
  if (!plan) return { text: "stub-ok" };
  if (toolResults === 0) return { tool: "read", args: { path: plan.file } };
  if (toolResults === 1) return plan.act(body);
  return { text: `done: ${asked}` };
};
const stub = await startStub(reply);
writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: OTHER.name, noExtensions: true, noSkills: true, builtinTools: ["read", "edit", "write", "bash"] });
const run = async (name) => {
  const before = stub.calls.length;
  let text;
  try { text = (await executor.completeChat({ agentId: "default", sessionKey: `agent:default:as-given-${name}`, model: OTHER, messages: [{ role: "user", text: name }], transcriptEntries: [] })).text; }
  catch (error) { text = `turn failed: ${error instanceof Error ? error.message : String(error)}`; }
  return { text, calls: stub.calls.slice(before) };
};
const failures = [];
const check = (name, ok, detail) => { if (ok) console.log(`another model, ${name}: ok`); else { console.log(`another model, ${name}: FAILED: ${detail}`); failures.push(name); } };

writeFileSync(TEST_FILE, testOriginal);
const rename = await run("rename");
const renamed = readFileSync(TEST_FILE, "utf8");
const expectedRename = testOriginal.replaceAll("n(", "neutralize(");
check("rename (the review's probe)", rename.text === "done: rename" && renamed === expectedRename && JSON.stringify(seen.rename) === JSON.stringify(testOriginal.trim().split("\n")),
  `turn ${JSON.stringify(rename.text)}; the model saw ${JSON.stringify(seen.rename)}; the file is ${JSON.stringify(renamed)}, expected ${JSON.stringify(expectedRename)}`);

writeFileSync(BASH_FILE, bashOriginal);
const bash = await run("bash");
const bashed = readFileSync(BASH_FILE, "utf8");
const expectedBash = `GEMMA = "<|image|>"\nDEEPSEEK = "${RAW_DEEPSEEK}" # rewritten\n`;
check("bash rewrite", bash.text === "done: bash" && bashed === expectedBash && JSON.stringify(seen.bash) === JSON.stringify(bashOriginal.trim().split("\n")),
  `turn ${JSON.stringify(bash.text)}; the model saw ${JSON.stringify(seen.bash)}; the file is ${JSON.stringify(bashed)}, expected ${JSON.stringify(expectedBash)}`);
stub.close();
if (failures.length > 0) { console.error(`FAIL: ${failures.join(", ")}`); process.exit(1); }
NODE

echo "-- compaction (#549): Pi's summary request of a session that holds the token"
node --input-type=module <<'NODE' || section_failed "compaction (#549)"
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PiSessionExecutor, piSessionFileForKey } from "./packages/mindstone-gateway/dist/index.js";
import { SessionManager } from "./vendor/pi/packages/coding-agent/dist/core/session-manager.js";
const { startStub, usage, RAW_DEEPSEEK, DS, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub(() => ({ text: "## Goal\nsummary from the stub" }));
const root = join(process.env.TEMP_ROOT, "compaction");
const agentDir = join(root, "pi-agent");
const sessionDir = join(root, "pi-sessions");
const cwd = join(root, "work");
for (const dir of [agentDir, sessionDir, cwd]) mkdirSync(dir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
// A DeepSeek model: its summary request gets the DeepSeek form rewritten.
const model = DS;
const executor = new PiSessionExecutor({ projectRoot: process.cwd(), agentDir, sessionDir, cwd, defaultProvider: "stub", defaultModel: DS.name, noExtensions: true, noSkills: true });
const sessionKey = "agent:default:compact";
const sessionFile = piSessionFileForKey(sessionDir, sessionKey);
mkdirSync(join(sessionFile, ".."), { recursive: true });
const seeded = SessionManager.open(sessionFile, sessionDir, cwd);
let at = Date.now();
// Six rounds of about 6,000 tokens each, so Pi's default keepRecentTokens (20,000) leaves the first rounds to summarize.
for (let round = 0; round < 6; round++) {
  seeded.appendMessage({ role: "user", content: [{ type: "text", text: `Round ${round}: read the changelog.` }], timestamp: at++ });
  seeded.appendMessage({ role: "assistant", content: [{ type: "toolCall", id: `call_${round}`, name: "bash", arguments: { command: "sed -n 1,120p CHANGELOG.md" } }], api: "openai-completions", provider: "stub", model: DS.name, usage, stopReason: "toolUse", timestamp: at++ });
  seeded.appendMessage({ role: "toolResult", toolCallId: `call_${round}`, toolName: "bash", content: [{ type: "text", text: `round ${round}: the template contains \`${RAW_DEEPSEEK}\` ${"filler ".repeat(6000)}` }], isError: false, timestamp: at++ });
  seeded.appendMessage({ role: "assistant", content: [{ type: "text", text: `Read it, round ${round}.` }], api: "openai-completions", provider: "stub", model: DS.name, usage, stopReason: "stop", timestamp: at++ });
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
const { startStub, RAW_DEEPSEEK, DS, OTHER, modelsJson } = await import(new URL(`file://${process.env.TEMP_ROOT}/stub-provider.mjs`).href);

const stub = await startStub((body) => ({ text: body.response_format ? '{"keep":"none"}' : "A title" }));
const agentDir = join(process.env.TEMP_ROOT, "one-off", "pi-agent");
mkdirSync(agentDir, { recursive: true });
writeFileSync(join(agentDir, "models.json"), modelsJson(stub.port));
const provider = new PiMindStoneProvider({ projectRoot: process.cwd(), agentDir, defaultModel: DS.id });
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

const plain = await provider.completeExact({ model: DS.id, system: "Decide.", user: turn, maxTokens: 50, timeoutMs: 10_000 });
assert.equal(plain.structured, false);
check("memory call without a schema (completeExact)");

// The caller's response schema is like a tool definition: sent as given, a token in an enum included.
const schema = { type: "object", properties: { keep: { type: "string", enum: ["none", "<|image|>"] } }, required: ["keep"], additionalProperties: false };
const structured = await provider.completeExact({ model: DS.id, system: "Decide.", user: turn, maxTokens: 50, timeoutMs: 10_000, jsonSchema: { name: "decision", schema } });
assert.equal(structured.structured, true, "the structured call is reported as structured");
assert.equal(structured.text, '{"keep":"none"}', "the structured call returns the model's JSON");
const sent = check("memory call with a schema (completeExact)");
assert.equal(JSON.stringify(sent.body.response_format), JSON.stringify({ type: "json_schema", json_schema: { name: "decision", strict: true, schema } }), "the response schema is sent as given, its <|image|> enum value included");

// The direct Pi route's chat reply (no session): the token in the user's message.
const chat = await provider.completeChat({ agentId: "default", sessionKey: "agent:default:direct", model: DS, messages: [{ role: "user", text: turn }] });
assert.equal(chat.text, "A title", `the direct route's reply came back (got ${JSON.stringify(chat.text)})`);
check("direct route chat (completeChat)");
// (a) Another model, no image: sent as given.
const before = stub.calls.length;
await provider.completeBrief({ modelId: OTHER.id, system: "Write a title.", user: turn, maxTokens: 50, timeoutMs: 10_000 });
const otherCall = stub.calls.at(-1);
assert.ok(stub.calls.length > before && otherCall.body.model === "glm-5.3-flash" && otherCall.status === 200 && otherCall.raw.includes(RAW_DEEPSEEK) && !otherCall.raw.includes("＜"), "a title from another model: the token goes out as it is");
console.log("one-off calls: ok");
stub.close();
NODE

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "== Model control tokens smoke test FAILED: ${FAILED[*]} =="
  exit 1
fi
echo "== Model control tokens smoke test passed =="
