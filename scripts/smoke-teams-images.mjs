// The test half of scripts/smoke-teams-images.sh (#785, slice b), run by it. Phases: `units` (IU, no gateway), `main`
// (I1, I4 to I10, I12, FLi's request rows; seer reads images), `plain` (I2), `described` (I3), `approval` (IA), `leak`
// (FLi, after the gateway stopped). Exits 1 at the first failed row, naming it.
import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const PHASE = process.argv[2];
const { BASE, TEAMS_STUB_URL: STUB, TEAMS_STUB_OTHER_URL: OTHER, DATA, LOG_DIR } = process.env;
const TENANT = process.env.TEAMS_SMOKE_TENANT_ID;
const BOT_ID = `28:${process.env.TEAMS_SMOKE_APP_ID}`;
const SERVICE_URL = `${STUB}/teams/`;
const SENDER = "0a0a0a0a-0000-4000-8000-00000000000a";
const FILE_CT = "application/vnd.microsoft.teams.file.download.info";
// FLi: every image id and query carries this; it must appear nowhere the gateway writes.
const IMARK = "IMGMARK-4b7e1a";
const TOKEN_MARK = process.env.STUB_TEAMS_TOKEN_MARK;
// A real 1x1 PNG.
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";

const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  process.exit(1);
};
const same = (row, got, want, what) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) F(row, `${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const files = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/connectors/teams-files.js`);

function walk(dir, out = []) {
  if (!existsSync(dir)) return out;
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    const stat = statSync(full);
    if (stat.isDirectory()) walk(full, out);
    else if (stat.isFile()) out.push(full);
  }
  return out;
}
const holding = (needle) => walk(DATA).filter((path) => readFileSync(path).includes(needle));

if (PHASE === "units") {
  delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
  delete process.env.MINDSTONE_TEAMS_STUB_FILES_ORIGIN;
  // IU: an inline image's location, on the parsed path only.
  for (const [url, want] of [
    ["https://smba.trafficmanager.net/amer/v3/attachments/0-cus-d1-abc/views/original", true],
    ["https://smba.trafficmanager.net/amer/v3/attachments/0-cus-d1-abc/views/thumbnail", false],
    ["https://smba.trafficmanager.net/amer/x?next=/v3/attachments/a/views/original", false],
    ["https://smba.trafficmanager.net/amer/x#/v3/attachments/a/views/original", false],
    ["https://smba.trafficmanager.net/amer/v3/attachments/a%2Fb/views/original", false],
    ["not an address", false],
  ]) same("IU", files.teamsInlineImageUrl(url), want, `an inline image location: ${url}`);
  // IU: under the serviceUrl: same origin, https, the path under the service URL's path.
  const svc = "https://smba.trafficmanager.net/amer/";
  for (const [url, base, want] of [
    ["https://smba.trafficmanager.net/amer/v3/attachments/a/views/original", svc, true],
    ["https://smba.trafficmanager.net/amer/v3/attachments/a/views/original", "https://smba.trafficmanager.net/amer", true],
    ["https://smba.trafficmanager.net/americas/v3/attachments/a/views/original", svc, false],
    ["https://smba.trafficmanager.net/emea/v3/attachments/a/views/original", svc, false],
    ["https://smba.trafficmanager.net/amer/../emea/v3/attachments/a/views/original", svc, false],
    ["https://evil.test/amer/v3/attachments/a/views/original", svc, false],
    ["https://smba.trafficmanager.net:8443/amer/v3/attachments/a/views/original", svc, false],
    ["http://smba.trafficmanager.net/amer/v3/attachments/a/views/original", svc, false],
    ["http://smba.trafficmanager.net/amer/v3/attachments/a/views/original", "http://smba.trafficmanager.net/amer/", false],
    ["https://smba.trafficmanager.net/amer/v3/attachments/a/views/original", undefined, false],
    ["https://evil@smba.trafficmanager.net/amer/v3/attachments/a/views/original", svc, false],
    ["https://u:p@smba.trafficmanager.net/amer/v3/attachments/a/views/original", svc, false],
  ]) same("IU", files.teamsUnderServiceUrl(url, base), want, `under the serviceUrl: ${url} under ${base}`);
  // IU: the format from the bytes.
  for (const [bytes, want] of [
    [[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0], "image/png"],
    [[0xff, 0xd8, 0xff, 0xe0], "image/jpeg"],
    [[...Buffer.from("GIF89a")], "image/gif"],
    [[...Buffer.from("GIF87a")], "image/gif"],
    [[...Buffer.from("RIFF"), 0, 0, 0, 0, ...Buffer.from("WEBP")], "image/webp"],
    [[...Buffer.from("RIFF"), 0, 0, 0, 0, ...Buffer.from("WAVE")], undefined],
    [[...Buffer.from("BM")], undefined],
    [[...Buffer.from("<svg")], undefined],
    [[0x89, 0x50, 0x4e], undefined],
  ]) same("IU", files.teamsImageMimeType(Uint8Array.from(bytes)), want, `the format of ${JSON.stringify(bytes.slice(0, 6))}`);

  // IU: the fetch. Two local hosts: the "Bot API" (the serviceUrl) and a storage host it redirects to.
  const requests = [];
  const server = (handler) => new Promise((resolve) => {
    const s = createServer((req, res) => {
      requests.push({ host: req.headers.host, path: req.url.split("?")[0], authorization: req.headers.authorization ?? null });
      handler(req, res);
    });
    s.listen(0, "127.0.0.1", () => resolve(s));
  });
  let storage;
  const bot = await server((req, res) => {
    if (req.url.includes("/redirect/")) {
      res.writeHead(302, { location: `http://127.0.0.1:${storage.address().port}/bytes?${IMARK}` });
      return res.end();
    }
    res.writeHead(200, { "content-type": "image/png" });
    res.end(Buffer.from(PNG, "base64"));
  });
  storage = await server((req, res) => {
    res.writeHead(200, { "content-type": "application/octet-stream" });
    res.end(Buffer.from(PNG, "base64"));
  });
  const botOrigin = `http://127.0.0.1:${bot.address().port}`;
  process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
  process.env.MINDSTONE_TEAMS_STUB_FILES_ORIGIN = `${botOrigin},http://127.0.0.1:${storage.address().port}`;
  let asked = 0;
  const token = async () => {
    asked += 1;
    return "bot-tok-785b";
  };
  const serviceUrl = `${botOrigin}/amer/`;
  // Off the serviceUrl: refused before the token is asked for, with no request.
  same("IU", (await files.fetchTeamsImage({ contentUrl: `${botOrigin}/emea/v3/attachments/a/views/original`, serviceUrl }, { token })).reason, "unavailable", "an image off the serviceUrl");
  same("IU", [asked, requests.length], [0, 0], "token asks and requests for an image off the serviceUrl");
  // Under it: fetched with the token, typed by its bytes.
  const read = await files.fetchTeamsImage({ contentUrl: `${botOrigin}/amer/v3/attachments/a/views/original`, serviceUrl }, { token });
  same("IU", [read.ok, read.mimeType, read.data], [true, "image/png", PNG], "an image under the serviceUrl");
  same("IU", requests.at(-1).authorization, "Bearer bot-tok-785b", "the token on the Bot API request");
  // A redirect to another host: followed, without the token.
  const redirected = await files.fetchTeamsImage({ contentUrl: `${botOrigin}/amer/redirect/v3/attachments/a/views/original`, serviceUrl }, { token });
  same("IU", [redirected.ok, redirected.mimeType], [true, "image/png"], "an image redirected to a storage host");
  same("IU", requests.slice(-2).map((r) => [r.path.startsWith("/amer/") ? "bot" : r.path, r.authorization]), [["bot", "Bearer bot-tok-785b"], ["/bytes", null]], "the token across a redirect to another host");
  // A token that fails, or never comes: refused, with no request.
  const before = requests.length;
  same("IU", (await files.fetchTeamsImage({ contentUrl: `${botOrigin}/amer/v3/attachments/a/views/original`, serviceUrl }, { token: async () => { throw new Error("no"); } })).reason, "unavailable", "a token that fails");
  const hung = files.fetchTeamsImage({ contentUrl: `${botOrigin}/amer/v3/attachments/a/views/original`, serviceUrl }, { token: () => new Promise(() => {}), tokenTimeoutMs: 1_000 });
  same("IU", await Promise.race([hung.then((r) => r.reason), sleep(6_000).then(() => "still waiting")]), "unavailable", "a token that never comes");
  same("IU", requests.length, before, "requests with no token");
  bot.close();
  storage.close();
  console.log("units ok");
  process.exit(0);
}

const gw = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const UNSUPPORTED = gw.TEAMS_FILE_UNSUPPORTED_TEXT;
const UNAVAILABLE = gw.TEAMS_FILE_UNAVAILABLE_TEXT;
const NOTE = gw.IMAGE_ATTACHED_NOTE;

if (PHASE === "leak") {
  // FLi: the bot token and the images' path and query marker appear nowhere the gateway writes.
  const places = [join(LOG_DIR, "gateway.log"), process.env.SEER_BODIES, process.env.PLAIN_BODIES, ...walk(DATA)];
  for (const [needle, what] of [[TOKEN_MARK, "the bot token"], [IMARK, "an image's path or query"], [PNG.slice(0, 40), "an image's data (hosted or data:)"]]) {
    const searched = needle === PNG.slice(0, 40) ? places.filter((path) => path !== process.env.SEER_BODIES && path !== process.env.PLAIN_BODIES) : places;
    const found = searched.filter((path) => path && existsSync(path) && readFileSync(path).includes(needle));
    same("FLi", found.map((path) => path.replace(DATA, "<data>").replace(LOG_DIR, "<logs>")), [], `files holding ${what}`);
  }
  console.log("leak ok");
  process.exit(0);
}

const sentList = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
const imageRequests = async () => (await (await fetch(`${STUB}/_test/image-requests`)).json()).requests;
const fileRequests = async () => (await (await fetch(`${STUB}/_test/file-requests`)).json()).requests;
const setImages = async (map) => fetch(`${STUB}/_test/images`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ images: map }) });
const setFiles = async (map) => fetch(`${STUB}/_test/files`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ files: map }) });
const bodies = (file) => (existsSync(file) ? readFileSync(file, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
const seer = () => bodies(process.env.SEER_BODIES);
const plain = () => bodies(process.env.PLAIN_BODIES);
// The user messages of a request a model got, each as { text, images }.
const userMessages = (body) => (body?.messages ?? []).filter((m) => m.role === "user").map((m) => {
  const parts = typeof m.content === "string" ? [{ type: "text", text: m.content }] : m.content ?? [];
  return { text: parts.filter((p) => p.type === "text").map((p) => p.text).join("\n"), images: parts.filter((p) => p.type === "image_url").map((p) => p.image_url?.url ?? "") };
});
const lastUser = (list) => userMessages(list.at(-1)).at(-1) ?? { text: "", images: [] };
const auditLines = () => {
  const file = join(DATA, "admin", "audit.jsonl");
  return existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
};
const storedUserTexts = (mark) => walk(DATA).filter((path) => path.endsWith(".jsonl")).flatMap((path) => readFileSync(path, "utf8").split("\n").filter((line) => line.includes(mark))).map((line) => {
  try {
    return JSON.parse(line);
  } catch {
    return {};
  }
}).filter((entry) => entry.role === "user").map((entry) => entry.text);

const imageUrl = (id, origin = STUB, path = "/teams") => `${origin}${path}/v3/attachments/${IMARK}-${id}/views/original?${IMARK}`;
const image = (id, extra = {}) => ({ contentType: "image/png", contentUrl: imageUrl(id), ...extra });
const fileAttachment = (name, id) => ({ contentType: FILE_CT, name, content: { downloadUrl: `${STUB}/sharepoint/${id}?tempauth=${IMARK}`, fileType: name.split(".").pop() } });
function activity(conv, type, text, attachments, extra = {}) {
  return {
    type: "message",
    id: `act-${randomUUID()}`,
    timestamp: new Date().toISOString(),
    serviceUrl: SERVICE_URL,
    channelId: "msteams",
    from: { id: `29:${SENDER.slice(0, 8)}`, name: "Smoke sender", aadObjectId: SENDER },
    recipient: { id: BOT_ID, name: "MindStone" },
    conversation: { id: conv, conversationType: type, tenantId: TENANT },
    channelData: { tenant: { id: TENANT } },
    ...(text === undefined ? {} : { text }),
    ...(attachments ? { attachments } : {}),
    ...extra,
  };
}
async function post(act) {
  const res = await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${BASE}/api/messages`, activity: act, jwt: {} }) });
  return (await res.json()).status;
}
/** Sends an activity; returns the reply texts that came back. */
async function send(row, act) {
  const before = (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).length;
  const status = await post(act);
  if (status !== 200) F(row, `the gateway answered the activity ${status}`);
  const until = Date.now() + 30_000;
  while (Date.now() < until) {
    const replies = (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).slice(before);
    if (replies.length) {
      await sleep(1_000);
      return (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).slice(before).map((entry) => entry.body.text);
    }
    await sleep(150);
  }
  return [];
}
const dm = (name) => `a:dm-images-${name}`;
const mention = { entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT_ID, name: "MindStone" } }] };
/** A refusal: the fixed line alone (an image has no name), no model call, nothing stored. */
async function refused(row, act, constant, mark) {
  const calls = seer().length + plain().length;
  const replies = await send(row, act);
  same(row, replies, [constant], "the reply");
  same(row, seer().length + plain().length, calls, "model calls");
  same(row, holding(mark).length, 0, `stored files holding ${mark}`);
}
const answered = (row, replies, sentinel) => {
  if (!replies.length || !String(replies[0]).includes(sentinel)) F(row, `the reply: ${JSON.stringify(replies)}`);
};
const botRequests = async (id) => (await imageRequests()).filter((r) => r.id === `${IMARK}-${id}`);

if (PHASE === "main") {
  const big = Buffer.alloc(files.TEAMS_IMAGE_MAX_BYTES + 1, 0);
  Buffer.from(PNG, "base64").copy(big);
  await setImages({
    ...Object.fromEntries(["p1", "p1b", "g", "c", "doc", "s0", "s1", "s2", "s3", "s4", "s1st"].map((id) => [`${IMARK}-${id}`, { bodyBase64: PNG, contentType: "image/png" }])),
    [`${IMARK}-r1`]: { location: `${OTHER}/imgstore/${IMARK}-r1s?${IMARK}` },
    [`${IMARK}-r1s`]: { bodyBase64: PNG, contentType: "application/octet-stream" },
    [`${IMARK}-big`]: { bodyBase64: big.toString("base64"), contentType: "image/png" },
    [`${IMARK}-text`]: { body: "not an image", contentType: "image/png" },
    [`${IMARK}-fails`]: { status: 500 },
  });
  await setFiles({ notes: { body: "# Notes\nI10-BODY\n", contentType: "text/plain" } });

  // I1: a 1:1 image reaches a model that reads images, fetched with the bot token; the stored text has the note.
  {
    const replies = await send("I1", activity(dm("i1"), "personal", "I1-MARK what is this", [image("p1")]));
    answered("I1", replies, "SEER-SAW");
    const user = lastUser(seer());
    same("I1", user.images.length, 1, "images the model got");
    if (!user.images[0].startsWith(`data:image/png;base64,${PNG.slice(0, 20)}`)) F("I1", `the image the model got: ${user.images[0].slice(0, 60)}`);
    if (!user.text.includes("I1-MARK what is this")) F("I1", "the model didn't get the message's text");
    const requests = await botRequests("p1");
    same("I1", requests.map((r) => [r.path, (r.authorization ?? "").startsWith(`Bearer ${TOKEN_MARK}-`)]), [["bot", true]], "the Bot API request and its token");
    same("I1", storedUserTexts("I1-MARK"), [`I1-MARK what is this\n${NOTE}`], "the stored text");
    // An image's data is kept only where Pi keeps a turn's images (its session files), as for a Console turn; the
    // whole runtime is searched, so a copy anywhere else fails here.
    const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
    const where = walk(runtime).filter((path) => readFileSync(path).includes(PNG.slice(0, 40))).map((path) => path.slice(runtime.length + 1).split("/")[0]);
    same("I1", [...new Set(where)], ["pi-sessions"], "where an image's data is kept");
    // An image-only message: answered; its stored text is the note alone (blank text left out, as a Console turn).
    const notesOnly = () => storedUserTexts("[An image was attached here").filter((text) => text === NOTE).length;
    const notesBefore = notesOnly();
    const only = await send("I1", activity(dm("i1b"), "personal", undefined, [image("p1b")]));
    same("I1", notesOnly(), notesBefore + 1, "stored texts that are the note alone, after an image-only message");
    answered("I1", only, "SEER-SAW");
    same("I1", lastUser(seer()).images.length, 1, "images the model got for an image-only message");
    // An image is something the model sees: no attachment-only stand-in, as a Console turn with an image has none.
    if (lastUser(seer()).text.includes(gw.TEAMS_ATTACHMENT_ONLY_TEXT)) F("I1", "an image-only message got the attachment-only text");
  }
  // I4: a group chat message that mentions the bot; I5: a channel message. Their images are read.
  for (const [row, conv, type, id] of [["I4", "19:group-images@thread.v2", "groupChat", "g"], ["I5", "19:chan-images@thread.tacv2", "channel", "c"]]) {
    const replies = await send(row, activity(conv, type, `<at>MindStone</at> ${row}-MARK`, [image(id)], mention));
    answered(row, replies, "SEER-SAW");
    same(row, lastUser(seer()).images.length, 1, "images the model got");
    same(row, (await botRequests(id)).length, 1, "Bot API requests");
  }
  // I4n: a group chat message that doesn't mention the bot: not answered, and its image is never fetched.
  {
    const conv = "19:group-images@thread.v2";
    const requests = (await imageRequests()).length;
    const sentBefore = (await sentList()).filter((entry) => entry.conversationId === conv).length;
    same("I4n", await post(activity(conv, "groupChat", "I4N-MARK no mention", [image("g")])), 200, "the gateway's answer");
    await sleep(3_000);
    same("I4n", (await imageRequests()).length, requests, "requests for an unanswered message's image");
    same("I4n", (await sentList()).filter((entry) => entry.conversationId === conv).length, sentBefore, "replies");
    same("I4n", storedUserTexts("I4N-MARK"), [`I4N-MARK no mention\n${NOTE}`], "the stored text (the image as a note)");
  }
  // I6: off the serviceUrl: refused, never fetched; not an inline image: skipped, the message answered.
  {
    const requests = (await imageRequests()).length;
    for (const [i, url] of [
      imageUrl("off-origin", OTHER),
      imageUrl("off-path", STUB, "/teamsx"),
      `${STUB}/teams/../other/v3/attachments/${IMARK}-off-dots/views/original?${IMARK}`,
    ].entries()) {
      await refused("I6", activity(dm(`i6-${i}`), "personal", `I6-MARK-${i}`, [image("x", { contentUrl: url })]), UNAVAILABLE, `I6-MARK-${i}`);
    }
    same("I6", (await imageRequests()).length, requests, "image requests for images off the serviceUrl");
    // Skipped: a thumbnail's path, and an inline image's path on an attachment that isn't an image (its bytes are a PNG).
    const skipped = await send("I6", activity(dm("i6-skip"), "personal", "I6-SKIP", [image("x", { contentUrl: `${STUB}/teams/v3/attachments/${IMARK}-thumb/views/thumbnail` }), image("p1", { contentType: "text/html" })]));
    answered("I6", skipped, "SEER-SAW");
    same("I6", [lastUser(seer()).images.length, (await imageRequests()).length], [0, requests], "an attachment that isn't an inline image");
  }
  // I7: a redirect to a storage host is followed, and the token doesn't go there.
  {
    const replies = await send("I7", activity(dm("i7"), "personal", "I7-MARK", [image("r1")]));
    answered("I7", replies, "SEER-SAW");
    same("I7", lastUser(seer()).images.length, 1, "images the model got");
    const store = await botRequests("r1s");
    same("I7", store.map((r) => [r.path, r.authorization]), [["store", null]], "the storage request and its Authorization header");
  }
  // I8: over 5 MiB, bytes that aren't an image: unsupported; a failed download: unavailable.
  await refused("I8", activity(dm("i8a"), "personal", "I8-MARK-A", [image("big")]), UNSUPPORTED, "I8-MARK-A");
  await refused("I8", activity(dm("i8b"), "personal", "I8-MARK-B", [image("text")]), UNSUPPORTED, "I8-MARK-B");
  await refused("I8", activity(dm("i8c"), "personal", "I8-MARK-C", [image("fails")]), UNAVAILABLE, "I8-MARK-C");
  // I9: five images: four read, the fifth noted as a Console turn's and never fetched.
  {
    const replies = await send("I9", activity(dm("i9"), "personal", "I9-MARK", ["s0", "s1", "s2", "s3", "s4"].map((id) => image(id))));
    answered("I9", replies, "SEER-SAW");
    const user = lastUser(seer());
    same("I9", user.images.length, 4, "images the model got");
    if (!user.text.includes("not read: only the first 4 images in a message are read")) F("I9", `the fifth image's note: ${user.text.slice(-400)}`);
    same("I9", (await botRequests("s4")).length, 0, "requests for the fifth image");
  }
  // I10: an image and a document in one 1:1 message: the block, then the text, then the image.
  {
    const replies = await send("I10", activity(dm("i10"), "personal", "I10-MARK", [fileAttachment("notes.md", "notes"), image("doc")]));
    answered("I10", replies, "SEER-SAW");
    const user = lastUser(seer());
    same("I10", user.images.length, 1, "images the model got");
    const at = (needle) => user.text.indexOf(needle);
    if (!(at("Attached document(s):") >= 0 && at("I10-BODY") > at("Attached document(s):") && at("I10-MARK") > at("I10-BODY"))) F("I10", `the block and the text: ${user.text.slice(0, 300)}`);
    same("I10", storedUserTexts("I10-MARK").map((text) => text.endsWith(`I10-MARK\n${NOTE}`)), [true], "the stored text ends with the message and the note");
  }
  // ID: an image sent in the message itself (a data: address): read as a Console turn's image part is, never fetched.
  {
    const dataImage = (type, data = PNG) => ({ contentType: "image/png", contentUrl: `data:${type};base64,${data}` });
    const requests = (await imageRequests()).length;
    const replies = await send("ID", activity(dm("id1"), "personal", "ID-MARK-1", [dataImage("image/png")]));
    same("ID", (await imageRequests()).length, requests, "image requests for a data: image");
    answered("ID", replies, "SEER-SAW");
    const user = lastUser(seer());
    same("ID", user.images.length, 1, "images the model got for a data: image");
    if (!user.images[0].startsWith(`data:image/png;base64,${PNG.slice(0, 20)}`)) F("ID", `the data: image the model got: ${user.images[0].slice(0, 60)}`);
    same("ID", storedUserTexts("ID-MARK-1"), [`ID-MARK-1\n${NOTE}`], "the stored text");
    // Another type: the reader's note, and the turn still runs, as for a Console turn.
    const svg = await send("ID", activity(dm("id2"), "personal", "ID-MARK-2", [dataImage("image/svg+xml", Buffer.from("<svg/>").toString("base64"))]));
    answered("ID", svg, "SEER-SAW");
    same("ID", lastUser(seer()).images.length, 0, "images the model got for an svg data: image");
    if (!lastUser(seer()).text.includes("not read: its type (image/svg+xml) is not one that is read")) F("ID", `the svg note: ${lastUser(seer()).text.slice(-300)}`);
    // The shared count: four hosted images, then a data: image (the fifth, noted); a data: image first, then four
    // hosted ones (the fourth hosted one is the fifth image: noted, never fetched).
    const four = ["s0", "s1", "s2", "s3"].map((id) => image(id));
    const hostedRequests = async () => (await imageRequests()).filter((r) => r.id.startsWith(`${IMARK}-s`)).length;
    const hostedBefore = await hostedRequests();
    await send("ID", activity(dm("id3"), "personal", "ID-MARK-3", [...four, dataImage("image/png")]));
    same("ID", lastUser(seer()).images.length, 4, "images the model got for four hosted images and a data: one");
    if (!lastUser(seer()).text.includes("not read: only the first 4 images in a message are read")) F("ID", "the fifth (data:) image isn't noted");
    await send("ID", activity(dm("id3c"), "personal", "ID-MARK-3C", [...four, dataImage("image/svg+xml", Buffer.from("<svg/>").toString("base64"))]));
    if (!lastUser(seer()).text.includes("not read: its type (image/svg+xml) is not one that is read")) F("ID", "a fifth data: image the reader can't use doesn't get the reader's own note");
    const fifth = (await botRequests("s3")).length;
    await send("ID", activity(dm("id4"), "personal", "ID-MARK-4", [dataImage("image/png"), ...four]));
    same("ID", lastUser(seer()).images.length, 4, "images the model got for a data: image and four hosted ones");
    same("ID", (await botRequests("s3")).length, fifth, "requests for the fifth image (hosted, after a data: one)");
    same("ID", (await hostedRequests()) - hostedBefore, 11, "hosted image requests for the three messages (4, 4, then 3)");
    // An activity over the route's 256 KiB: 413, no turn (and no reply: #793).
    const calls = seer().length;
    const big = activity(dm("id5"), "personal", "ID-MARK-5", [dataImage("image/png", "A".repeat(300 * 1024))]);
    same("ID", await post(big), 413, "the gateway's answer to an activity over 256 KiB");
    await sleep(1_000);
    same("ID", seer().length, calls, "model calls for it");
  }
  // I12: an activity whose serviceUrl isn't allowlisted, with an image under it: refused, nothing fetched.
  {
    const requests = (await imageRequests()).length;
    const stats = async () => (await (await fetch(`${STUB}/_test/stats`)).json()).tokenRequests;
    const tokensBefore = await stats();
    const act = activity(dm("i12"), "personal", "I12-MARK", [{ contentType: "image/png", contentUrl: imageUrl("s1st", OTHER) }], { serviceUrl: `${OTHER}/teams/` });
    same("I12", await post(act), 403, "the gateway's answer to an activity whose serviceUrl isn't allowlisted");
    await sleep(2_000);
    same("I12", (await imageRequests()).length, requests, "requests to the stub's Bot API for it (any path)");
    same("I12", await stats(), tokensBefore, "token requests for it");
  }
  // FLi: the bot token went only to the serviceUrl's host, and never with a file download.
  {
    const serviceHost = new URL(SERVICE_URL).host;
    const stray = (await imageRequests()).filter((r) => r.host !== serviceHost && r.authorization !== null);
    same("FLi", stray.length, 0, "image requests to another host with an Authorization header");
    same("FLi", (await fileRequests()).filter((r) => r.authorization !== null).length, 0, "file requests with an Authorization header");
    const replies = (await sentList()).map((entry) => JSON.stringify(entry.body));
    same("FLi", replies.filter((text) => text.includes(TOKEN_MARK) || text.includes(IMARK)).length, 0, "replies holding the bot token or an image's marker");
  }
  console.log("main ok");
} else if (PHASE === "plain") {
  await setImages({ [`${IMARK}-q`]: { bodyBase64: PNG, contentType: "image/png" } });
  // I2: a model that can't see images, no vision model: the no-vision note, and no image sent to it.
  const replies = await send("I2", activity(dm("i2"), "personal", "I2-MARK", [image("q")]));
  answered("I2", replies, "PLAIN-ANSWERED");
  const user = lastUser(plain());
  same("I2", user.images.length, 0, "images sent to a model that can't see them");
  if (!user.text.includes("no vision model is set")) F("I2", `the no-vision note: ${user.text.slice(-400)}`);
  console.log("plain ok");
} else if (PHASE === "described") {
  await setImages({ [`${IMARK}-d`]: { bodyBase64: PNG, contentType: "image/png" } });
  // I3: a vision model set: it describes the image; the answering model gets the description, not the image.
  const seerBefore = seer().length;
  const replies = await send("I3", activity(dm("i3"), "personal", "I3-MARK", [image("d")]));
  answered("I3", replies, "PLAIN-ANSWERED");
  const describe = seer().slice(seerBefore);
  same("I3", describe.length, 1, "calls to the vision model");
  same("I3", lastUser(describe).images.length, 1, "images the vision model got");
  const user = lastUser(plain());
  same("I3", user.images.length, 0, "images sent to the answering model");
  if (!user.text.includes("a vision model (seer/stub-model) described it")) F("I3", `the description note: ${user.text.slice(-400)}`);
  console.log("described ok");
} else if (PHASE === "approval") {
  await setImages({ [`${IMARK}-fails`]: { status: 500 }, [`${IMARK}-text`]: { body: "not an image", contentType: "image/png" } });
  // IA: an image refused while replies wait for approval: the exact constant alone, audited by id.
  const before = auditLines().length;
  await refused("IA", activity(dm("ia1"), "personal", "IA-MARK-1", [image("fails")]), UNAVAILABLE, "IA-MARK-1");
  await refused("IA", activity(dm("ia2"), "personal", "IA-MARK-2", [image("text")]), UNSUPPORTED, "IA-MARK-2");
  same("IA", auditLines().slice(before).filter((line) => line.action === "connector_notice_unreviewed").map((line) => [line.notice, line.conversation]), [["teams_file_unavailable", dm("ia1")], ["teams_file_unsupported", dm("ia2")]], "the unreviewed-send audit lines");
  // The wording names each type's own limits, and only that exact text may go out under the id.
  same("IA", UNSUPPORTED, "I can't read that file, so I didn't send your message to the agent. I can read text files (.txt, .md, .csv, .json) up to 1 MB each, at most 5 per message, and images (PNG, JPEG, GIF, WebP) up to 5 MB each.", "the unsupported line");
  same("IA", [
    gw.unreviewedNoticeAllowed("teams_file_unsupported", UNSUPPORTED),
    gw.unreviewedNoticeAllowed("teams_file_unsupported", "I can't read that file, so I didn't send your message to the agent. I can read text files (.txt, .md, .csv, .json) up to 1 MB, up to 5 at a time."),
  ], [true, false], "the allowlist for the new and the old wording");
  console.log("approval ok");
} else {
  F("phase", `unknown phase ${PHASE}`);
}
