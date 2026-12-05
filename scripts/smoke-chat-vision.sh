#!/usr/bin/env bash
# Images in a chat turn (#228). Two stub providers: "seer" (its model reads images, answers
# SEER-SAW) and "plain" (text only, answers PLAIN-ANSWERED). Each records the requests it gets.
#   1. A model that reads images gets the image itself; the next turn doesn't send it again.
#   2. A model that can't, with no vision model set, is told so and where to set one.
#   3. With routing.visionModel set, the vision model describes the image and the answering model
#      is told the description; a vision model that can't read images is said to have failed.
#   4. Links, other types and images past the fourth are not read, each with its reason.
#   5. Every form of the image note compares the same; the transcript holds no image data.
#   6. A regenerate after an image turn, and of the image turn, is taken back, for a model that reads
#      images and for a described image.
#   7. The stateless pi route reads images the same way.
#   8. An image is resized for a vision model's call and on the stateless route, as a session resizes it.
# Binds gateway port base+37; stubs pick free ports. Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-chat-vision.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 37))"
cleanup() {
  for pid in ${gateway_pid:-} ${seer_pid:-} ${plain_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Chat vision smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
export SEER_BODIES="${TEMP_RUNTIME}/seer-bodies.jsonl" PLAIN_BODIES="${TEMP_RUNTIME}/plain-bodies.jsonl"

STUB_OPENAI_SENTINEL=SEER-SAW STUB_OPENAI_RECORD_BODIES="${SEER_BODIES}" node scripts/stub-openai-server.mjs >"${TEMP_RUNTIME}/seer.json" &
seer_pid=$!
STUB_OPENAI_SENTINEL=PLAIN-ANSWERED STUB_OPENAI_RECORD_BODIES="${PLAIN_BODIES}" node scripts/stub-openai-server.mjs >"${TEMP_RUNTIME}/plain.json" &
plain_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/seer.json" && -s "${TEMP_RUNTIME}/plain.json" ]] && break; sleep 0.1; done
port() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
export SEER_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/seer.json")/v1" PLAIN_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/plain.json")/v1"

MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const providers: Array<[string, string, Array<"text" | "image">]> = [["seer", process.env.SEER_URL!, ["text", "image"]], ["plain", process.env.PLAIN_URL!, ["text"]]];
for (const [id, url, input] of providers) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [{ id: "stub-model", input }] });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
TS

# config <routing.defaultModel> [routing.visionModel]: the gateway reads its config on every turn.
config() {
  DEFAULT_MODEL="$1" VISION_MODEL="${2:-}" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: process.env.DEFAULT_MODEL, pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
if (process.env.VISION_MODEL) c.routing.visionModel = process.env.VISION_MODEL;
c.memory = { ...(c.memory ?? {}), autoRecall: false };
// Stream events written to the transcript carry the route metadata: no image data may go with it.
c.observability = { ...(c.observability ?? {}), runnerStream: { persistTranscriptEvents: true, eventTypes: ["substrate_event", "text_delta"] } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: "mindstone/default" } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
config "seer/stub-model"
env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="vision-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || fail "the gateway did not start: $(tail -20 "${TEMP_RUNTIME}/gateway.log")"

BASE_URL="${BASE}" node --input-type=module <<'JS' || fail "vision checks (see above)"
import fs from "node:fs";
const base = process.env.BASE_URL;
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
import zlib from "node:zlib";
// A real PNG of any size, so Pi resizes it (over 2000 px a side) and adds its own note to the message.
const crcTable = Array.from({ length: 256 }, (_, n) => { let c = n; for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0; });
const crc32 = (buf) => { let c = 0xffffffff; for (const b of buf) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
const chunk = (type, data) => { const len = Buffer.alloc(4); len.writeUInt32BE(data.length); const body = Buffer.concat([Buffer.from(type), data]); const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(body)); return Buffer.concat([len, body, crc]); };
const pngOf = (w, h) => { const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2; const raw = Buffer.alloc((w * 3 + 1) * h, 90); for (let y = 0; y < h; y += 1) raw[y * (w * 3 + 1)] = 0; return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr), chunk("IDAT", zlib.deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]).toString("base64"); };
const BIG = pngOf(2600, 60);
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
const png = (data = PNG) => ({ type: "image_url", image_url: { url: `data:image/png;base64,${data}`, detail: "auto" } });
const bodies = (file) => (fs.existsSync(file) ? fs.readFileSync(file, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
const seen = { seer: () => bodies(process.env.SEER_BODIES), plain: () => bodies(process.env.PLAIN_BODIES) };
// The same as the shell's config(): the gateway reads its config on every turn.
const config = (defaultModel, visionModel = "", mode = "pi-session") => {
  const p = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const c = JSON.parse(fs.readFileSync(p, "utf8"));
  c.routing = { ...c.routing, mode, defaultModel };
  if (visionModel) c.routing.visionModel = visionModel;
  else delete c.routing.visionModel;
  fs.writeFileSync(p, JSON.stringify(c, null, 2));
};
async function chat(conversation, content, options = {}) {
  const headers = { authorization: "Bearer vision-smoke-token", "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "x-mindstone-conversation-id": conversation };
  // As the Console sends a turn: the whole conversation, and the parent its client gave the user message.
  if (options.parent) Object.assign(headers, { "x-mindstone-history": "full", "x-mindstone-parent-message-id": options.parent });
  const res = await fetch(`${base}/v1/chat/completions`, {
    method: "POST",
    headers,
    body: JSON.stringify({ model: "mindstone/default", messages: options.messages ?? [{ role: "user", content }] }),
  });
  const body = await res.json().catch(() => ({}));
  if (res.status !== 200) fail(`${conversation}: status ${res.status} ${JSON.stringify(body).slice(0, 300)}`);
  return body.choices?.[0]?.message?.content ?? "";
}
// The user messages of a request a provider got, each as { text, images }.
const userMessages = (body) => (body.messages ?? []).filter((m) => m.role === "user").map((m) => {
  const parts = typeof m.content === "string" ? [{ type: "text", text: m.content }] : m.content ?? [];
  return { text: parts.filter((p) => p.type === "text").map((p) => p.text).join("\n"), images: parts.filter((p) => p.type === "image_url").map((p) => p.image_url?.url ?? "") };
});
const allText = (body) => JSON.stringify(body.messages ?? []);

// 1. A model that reads images gets the image itself.
let reply = await chat("v1", [{ type: "text", text: "What is in this screenshot?" }, png()]);
if (!reply.includes("SEER-SAW")) fail("1: the image turn was not answered by the model that reads images: " + reply);
let last = seen.seer().at(-1);
let users = userMessages(last);
if (users.at(-1).images.length !== 1 || !users.at(-1).images[0].startsWith("data:image/png;base64," + PNG.slice(0, 20))) fail("1: the model that reads images did not get the image: " + JSON.stringify(users.at(-1)).slice(0, 300));
if (!users.at(-1).text.includes("What is in this screenshot?")) fail("1: the message's text did not go with its image");
if (allText(last).includes("can't see images")) fail("1: a model that reads images was told it can't see them");
// ... and the next turn doesn't send that image again.
reply = await chat("v1", "And what colour is it?");
last = seen.seer().at(-1);
users = userMessages(last);
if (users.length < 2) fail("1: the second turn's request did not hold the first turn: " + allText(last).slice(0, 300));
if (users.some((m) => m.images.length > 0)) fail("1: an earlier image was sent again on the next turn");
if (!users[0].text.includes("shown on that turn")) fail("1: the earlier image's place does not say it was shown on its turn: " + users[0].text.slice(0, 300));

// 2. A model that can't see images, with no vision model set: told so, and where to set one.
config("plain/stub-model");
const plainBefore = seen.plain().length;
reply = await chat("v2", [{ type: "text", text: "Read this chart." }, png()]);
if (!reply.includes("PLAIN-ANSWERED")) fail("2: the image turn was not answered: " + reply);
last = seen.plain().at(-1);
if (seen.plain().length !== plainBefore + 1) fail("2: expected one request to the answering model");
users = userMessages(last);
if (users.at(-1).images.length > 0) fail("2: a model that can't see images was sent one");
for (const words of ["no vision model is set", "the Console's Models page", "Vision model", "routing.visionModel"]) {
  if (!users.at(-1).text.includes(words)) fail(`2: the note does not say "${words}": ${users.at(-1).text.slice(0, 400)}`);
}

// 3. With a vision model: it describes the image, and the answering model is told the description.
config("plain/stub-model", "seer/stub-model");
const seerBefore = seen.seer().length;
reply = await chat("v3", [{ type: "text", text: "What does this show?" }, png()]);
if (!reply.includes("PLAIN-ANSWERED")) fail("3: the image turn was not answered by the answering model: " + reply);
const describeCalls = seen.seer().slice(seerBefore);
if (describeCalls.length !== 1) fail(`3: expected one call to the vision model, got ${describeCalls.length}`);
if (userMessages(describeCalls[0]).at(-1).images.length !== 1) fail("3: the vision model was not sent the image");
if (!allText(describeCalls[0]).includes("You describe images")) fail("3: the vision model was not asked to describe it");
users = userMessages(seen.plain().at(-1));
if (users.at(-1).images.length > 0) fail("3: the answering model was sent the image");
if (!users.at(-1).text.includes("a vision model (seer/stub-model) described it: SEER-SAW")) fail("3: the answering model was not told the description: " + users.at(-1).text.slice(0, 400));
// A vision model that can't read images is said to have failed, and nothing is sent to it.
config("plain/stub-model", "plain/stub-model");
const plainCount = seen.plain().length;
await chat("v3b", [{ type: "text", text: "And this one?" }, png()]);
if (seen.plain().length !== plainCount + 1) fail("3: a vision model that can't read images was asked to describe one");
users = userMessages(seen.plain().at(-1));
if (!users.at(-1).text.includes("could not describe it (that model doesn't read images)")) fail("3: the failure is not said: " + users.at(-1).text.slice(0, 400));
// A vision model that isn't set up.
config("plain/stub-model", "nope/no-model");
await chat("v3c", [{ type: "text", text: "And this?" }, png()]);
users = userMessages(seen.plain().at(-1));
if (!users.at(-1).text.includes("could not describe it (no model of that name is set up)")) fail("3: an unknown vision model is not said: " + users.at(-1).text.slice(0, 400));

// 4. What isn't read, and why: a link, another type, a fifth image.
config("plain/stub-model", "seer/stub-model");
const seerCount = seen.seer().length;
await chat("v4", [
  { type: "text", text: "Several." },
  { type: "image_url", image_url: { url: "https://example.invalid/x.png" } },
  { type: "image_url", image_url: { url: `data:image/bmp;base64,${PNG}` } },
  png(), png(), png(), png(), png(),
]);
if (seen.seer().length - seerCount !== 4) fail(`4: expected 4 images described, got ${seen.seer().length - seerCount}`);
const text4 = userMessages(seen.plain().at(-1)).at(-1).text;
for (const words of ["not read: it was sent as a link, and only images sent in the message are read", "not read: its type (image/bmp) is not one that is read", "not read: only the first 4 images in a message are read"]) {
  if (!text4.includes(words)) fail(`4: the note does not say "${words}": ${text4.slice(0, 600)}`);
}
if ((text4.match(/described it: SEER-SAW/g) ?? []).length !== 4) fail("4: expected 4 descriptions in the message");
if (text4.indexOf("sent as a link") > text4.indexOf("image/bmp")) fail("4: the notes are not in the images' order");

// 6. Regenerate and edit, as the Console sends them (earlier turns as text alone, #284): taken back.
const ROOT = "00000000-0000-0000-0000-000000000000";
const takenBack = () => (fs.readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`, "utf8").match(/conversation taken back/g) ?? []).length;
// Pi adds its own note to a message whose image it resized ("[Image: original …]") or could not use
// ("[Image omitted: …]"); the session's copy must still compare the same.
for (const [label, defaultModel, visionModel, data, piNote] of [
  ["a model that reads images", "seer/stub-model", "", PNG, ""],
  ["a large image (resized by Pi)", "seer/stub-model", "", BIG, "[Image: original 2600x60"],
  ["an image Pi can't use", "seer/stub-model", "", "AAAABBBBCCCC", "[Image omitted:"],
  ["a described image", "plain/stub-model", "seer/stub-model", PNG, ""],
]) {
  config(defaultModel, visionModel);
  const conv = `v6-${label.replace(/\W+/g, "-")}`;
  const imageTurn = { role: "user", content: [{ type: "text", text: "What is in this one?" }, png(data)] };
  const a1 = { role: "assistant", content: await chat(conv, null, { parent: ROOT, messages: [imageTurn] }) };
  const q2 = { role: "user", content: "And the second question?" };
  const asText = { role: "user", content: "What is in this one?" };
  if (piNote && !allText(seen.seer().at(-1)).includes(piNote)) fail(`6: ${label}: control: the model's request does not hold Pi's note ${piNote}`);
  await chat(conv, null, { parent: "m1", messages: [asText, a1, q2] });
  let before = takenBack();
  await chat(conv, null, { parent: "m1", messages: [asText, a1, q2] });
  if (takenBack() !== before + 1) fail(`6: ${label}: a regenerate after the image turn was not taken back`);
  // The image turn itself, sent again with its image (a regenerate of its reply).
  before = takenBack();
  await chat(conv, null, { parent: ROOT, messages: [imageTurn] });
  if (takenBack() !== before + 1) fail(`6: ${label}: a regenerate of the image turn was not taken back`);
  const lastRequest = defaultModel.startsWith("seer") ? seen.seer().at(-1) : seen.plain().at(-1);
  const sent = userMessages(lastRequest);
  if (sent.filter((m) => m.text.includes("What is in this one?")).length !== 1) fail(`6: ${label}: the image turn is in the model's request more than once`);
  if (sent.some((m) => m.text.includes("And the second question?"))) fail(`6: ${label}: the taken-back turn is still in the model's request`);
}

// 8. An image is resized to the model's limits off the session route too: for a vision model's call,
// and on the stateless route, where the model is also given Pi's note.
config("plain/stub-model", "seer/stub-model");
await chat("v8a", [{ type: "text", text: "A wide one." }, png(BIG)]);
const describedBig = userMessages(seen.seer().at(-1)).at(-1).images[0] ?? "";
if (!describedBig.startsWith("data:image/") || describedBig.includes(BIG.slice(0, 200))) fail("8: the vision model was sent the image as it came, not resized");
config("seer/stub-model", "", "pi");
await chat("v8b", [{ type: "text", text: "Stateless, a wide one." }, png(BIG)]);
users = userMessages(seen.seer().at(-1));
if (users.at(-1).images.length !== 1 || users.at(-1).images[0].includes(BIG.slice(0, 200))) fail("8: the pi route sent the image as it came, not resized");
if (!users.at(-1).text.includes("[Image: original 2600x60")) fail("8: the pi route did not give the model Pi's note on the resize: " + users.at(-1).text.slice(0, 300));
// Two resized images: Pi's notes follow the images' order (the larger, slower one first).
const HUGE = pngOf(5000, 3000);
await chat("v8c", [{ type: "text", text: "Two of them." }, png(HUGE), png(BIG)]);
const twoText = userMessages(seen.seer().at(-1)).at(-1).text;
const first = twoText.indexOf("[Image: original 5000x3000"), second = twoText.indexOf("[Image: original 2600x60");
if (first < 0 || second < 0 || first > second) fail("8: Pi's notes are not in the images' order: " + twoText.slice(-400));

// 7. The stateless pi route reads images the same way.
config("seer/stub-model", "", "pi");
await chat("v7a", [{ type: "text", text: "Stateless, what is this?" }, png()]);
users = userMessages(seen.seer().at(-1));
if (users.at(-1).images.length !== 1 || !users.at(-1).text.includes("Stateless, what is this?")) fail("7: the pi route did not give a model that reads images the image: " + JSON.stringify(users.at(-1)).slice(0, 300));
config("plain/stub-model", "seer/stub-model", "pi");
await chat("v7b", [{ type: "text", text: "Stateless, and this?" }, png()]);
users = userMessages(seen.plain().at(-1));
if (users.at(-1).images.length > 0 || !users.at(-1).text.includes("described it: SEER-SAW")) fail("7: the pi route did not pass the vision model's description: " + users.at(-1).text.slice(0, 300));

// 5. Every note form compares the same as the stored one; the transcript holds no image data.
const { conversationTextHash } = await import(`${process.cwd()}/packages/mindstone-gateway/dist/console-conversation-path.js`);
const notes = await import(`${process.cwd()}/packages/mindstone-gateway/dist/turn-images.js`);
const stored = conversationTextHash("Look.\n[An image was attached here.]");
for (const form of ["Look.", "Look.\n" + notes.IMAGE_NO_VISION_NOTE, "Look.\n" + notes.imageDescribedNote("a/b", "A chart [with] brackets."), "Look.\n" + notes.imageNotReadNote("it was empty"), "Look.\n" + notes.EARLIER_IMAGE_NOTE, "Look.\n[An image was attached here. This MindStone gateway doesn't read images yet, so what it shows is unknown.]"]) {
  if (conversationTextHash(form) !== stored) fail("5: a note form compares differently: " + form.slice(0, 200));
}
if (conversationTextHash("Look at this.") === stored) fail("5: control: different text compared the same");
const transcripts = fs.readdirSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/transcripts`).map((name) => fs.readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/transcripts/${name}`, "utf8")).join("\n");
if (!transcripts.includes("[An image was attached here.]")) fail("5: control: no transcript holds the image note");
if (!transcripts.includes('"streamMetadata"')) fail("5: control: no stream event was written to a transcript, so the next check reads nothing");
if (transcripts.includes(PNG.slice(0, 30)) || transcripts.includes(BIG.slice(0, 60))) fail("5: a transcript holds an image's data");
console.log("vision checks passed");
JS
echo "PASS: a model that reads images gets the image and not again on the next turn; one that can't is told so and where to set a vision model; a vision model's description is passed on, and its failures are said; links, other types and images past the fourth are not read, each with its reason; a regenerate after or of an image turn is taken back; every note form compares the same; the transcript holds no image data"
