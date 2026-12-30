// The test half of scripts/smoke-teams-files.sh (#785), run by it. Phases: `units` (FU, no gateway), `main` (F1, F1e to F7,
// F2r, F2s, F2t, M, N, F9, FS; sendPolicy auto), `approval` (F8), `classification` (C), `leak` (FL, after the gateway
// stopped). Exits 1 at the first failed row, naming it.
import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const PHASE = process.argv[2];
const { BASE, TEAMS_STUB_URL: STUB, DATA, LOG_DIR } = process.env;
const TENANT = process.env.TEAMS_SMOKE_TENANT_ID;
const BOT_ID = `28:${process.env.TEAMS_SMOKE_APP_ID}`;
const SERVICE_URL = `${STUB}/teams/`;
const SENDER = "0a0a0a0a-0000-4000-8000-00000000000a";
const CT = "application/vnd.microsoft.teams.file.download.info";
// FL: every download address and redirect carries this in its query; it must appear nowhere the gateway writes.
const MARK = "FLMARK-6f1d0c";

const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  process.exit(1);
};
const same = (row, got, want, what) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) F(row, `${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const files = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/connectors/teams-files.js`);
const golden = JSON.parse(readFileSync(`${process.env.PROJECT_ROOT}/scripts/fixtures/teams-files-console-golden.json`, "utf8"));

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
  // FU: the SharePoint host rule, on the parsed hostname.
  delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
  const refused = (url) => files.teamsDownloadUrlProblem(url) !== undefined;
  for (const url of [
    "https://evilsharepoint.com/f?tempauth=1",
    "https://x.sharepoint.com.evil.com/f?tempauth=1",
    "https://x.sharepoint.com@evil.com/f?tempauth=1",
    "https://user:pw@contoso.sharepoint.com/f?tempauth=1",
    "https://contoso.sharepoint.com:8443/f?tempauth=1",
    "https://xn--ontoso-3ya.sharepoint.com/f?tempauth=1",
    "https://cöntoso.sharepoint.com/f?tempauth=1",
    "http://contoso.sharepoint.com/f?tempauth=1",
    "https://sharepoint.com/f?tempauth=1",
    "https://.sharepoint.com/f?tempauth=1",
    "not an address",
    `${STUB}/sharepoint/x?tempauth=1`,
  ]) if (!refused(url)) F("FU", `accepted as a SharePoint download address: ${url}`);
  for (const url of ["https://contoso.sharepoint.com/sites/x/_layouts/15/download.aspx?UniqueId=1&tempauth=v1.abc", "https://contoso-my.sharepoint.com/personal/a/_layouts/15/download.aspx?tempauth=1"]) {
    if (refused(url)) F("FU", `refused a SharePoint download address: ${url} (${files.teamsDownloadUrlProblem(url)})`);
  }
  // The stub origin is honored only with the stub flag.
  process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
  if (refused(`${STUB}/sharepoint/x?tempauth=1`)) F("FU", "the stub origin refused with the stub flag set");
  delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;

  // FU: tokens. Two local hosts stand in for SharePoint and a storage host it redirects to.
  const requests = [];
  const server = (handler) => new Promise((resolve) => {
    const s = createServer((req, res) => {
      requests.push({ host: req.headers.host, path: req.url.split("?")[0], authorization: req.headers.authorization ?? null });
      handler(req, res);
    });
    s.listen(0, "127.0.0.1", () => resolve(s));
  });
  let storage;
  const sp = await server((req, res) => {
    if (req.url.startsWith("/redirect")) {
      res.writeHead(302, { location: `http://127.0.0.1:${storage.address().port}/bytes?${MARK}` });
      return res.end();
    }
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("SP-BYTES");
  });
  storage = await server((req, res) => {
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("STORAGE-BYTES");
  });
  const spOrigin = `http://127.0.0.1:${sp.address().port}`;
  process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
  process.env.MINDSTONE_TEAMS_STUB_FILES_ORIGIN = `${spOrigin},http://127.0.0.1:${storage.address().port}`;
  const asked = [];
  const token = async (scope, tenantId) => {
    asked.push([scope, tenantId]);
    return "tok-785";
  };
  // No token, no tempauth: refused without a request.
  same("FU", (await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain` })).reason, "unavailable", "no token and no tempauth");
  same("FU", requests.length, 0, "requests for a URL that isn't pre-authorized, with no token");
  // With a token: sent to the downloadUrl's host, asked for its origin's .default, in the file's tenant.
  same("FU", (await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain`, tenantId: "file-tenant" }, { token, conversationTenantId: "conv-tenant" })).text, "SP-BYTES", "a download with a token");
  same("FU", [asked.at(-1), requests.at(-1)?.authorization], [[`${spOrigin}/.default`, "file-tenant"], "Bearer tok-785"], "the token's scope and tenant, and where it went");
  await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain` }, { token, conversationTenantId: "conv-tenant" });
  same("FU", asked.at(-1), [`${spOrigin}/.default`, "conv-tenant"], "the conversation's tenant when the file names none");
  // A redirect to another host: followed, without the token.
  same("FU", (await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/redirect`, tenantId: "t" }, { token })).text, "STORAGE-BYTES", "a download redirected to another host");
  same("FU", requests.slice(-2).map((r) => [r.path, r.authorization]), [["/redirect", "Bearer tok-785"], ["/bytes", null]], "the token across a redirect to another host");
  // A provider that fails is no token.
  const before = requests.length;
  same("FU", (await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain`, tenantId: "t" }, { token: async () => { throw new Error("no"); } })).reason, "unavailable", "a token provider that fails");
  same("FU", requests.length, before, "requests after a token provider failed, for a URL that isn't pre-authorized");
  // #837: the log line says why there was no token, in fixed words: a failure's own text only when it is the token
  // request's fixed wording, never anything else it says (here an address and a secret).
  const whyWith = async (provider) => (await files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain`, tenantId: "t" }, { token: provider })).why;
  same("FU", await whyWith(async () => { throw new Error(`https://evil.invalid/?x=${MARK}-SECRET`); }), "no file token (the file token request failed), and its address isn't pre-authorized", "a failed token's reason, with an address in the error");
  same("FU", await whyWith(async () => { throw new Error("Teams file token request failed: HTTP 401 (invalid_client)"); }), "no file token (Teams file token request failed: HTTP 401 (invalid_client)), and its address isn't pre-authorized", "the token request's own wording");
  same("FU", await whyWith(async () => { throw new Error("Teams file token request failed: HTTP 401 (invalid_client) https://evil.invalid/"); }), "no file token (the file token request failed), and its address isn't pre-authorized", "the token request's wording with anything after it");
  // A provider that never answers is cut off by the token's own time limit (the race is this test's own guard): no
  // token, so an address that isn't pre-authorized is refused, and a pre-authorized one is still fetched.
  const hung = () => new Promise(() => {});
  const hungPlain = files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain`, tenantId: "t" }, { token: hung, tokenTimeoutMs: 1_000 });
  same("FU", await Promise.race([hungPlain.then((r) => r.reason), sleep(6_000).then(() => "still waiting")]), "unavailable", "a token provider that never answers");
  same("FU", (await hungPlain).why, "no file token (the file token took too long), and its address isn't pre-authorized", "a late token's reason");
  const hungTempauth = files.fetchTeamsAttachment({ name: "a.txt", downloadUrl: `${spOrigin}/plain?tempauth=${MARK}`, tenantId: "t" }, { token: hung, tokenTimeoutMs: 1_000 });
  same("FU", await Promise.race([hungTempauth.then((r) => r.text ?? r.why), sleep(6_000).then(() => "still waiting")]), "SP-BYTES", "a pre-authorized address when the token provider never answers");
  same("FU", requests.at(-1)?.authorization, null, "the Authorization header with no token");
  sp.close();
  storage.close();
  delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
  delete process.env.MINDSTONE_TEAMS_STUB_FILES_ORIGIN;

  // FU: name cleaning.
  for (const [name, test] of [
    ["[x](https://evil.test).pdf", (q) => !/[[\]()]/.test(q) && !q.includes("https://")],
    ["<b>a</b>.pdf", (q) => !/[<>]/.test(q)],
    ["**a**.pdf", (q) => !q.includes("*")],
    ["line1\nline2.pdf", (q) => !/[\r\n]/.test(q) && q.includes("line1 line2")],
    [`${"A".repeat(300)}.pdf`, (q) => [...q].length <= 100],
    ["- list.txt", (q) => !q.startsWith("-")],
    ["1. list.txt", (q) => !/^\d+\./.test(q)],
    ["see www.evil.test", (q) => !q.includes("www.")],
    ["`code`|#h_x~.txt", (q) => !/[`|#_~]/.test(q)],
  ]) {
    const quoted = files.teamsQuotedFileName(name);
    if (!test(quoted)) F("FU", `the name ${JSON.stringify(name)} quoted as ${JSON.stringify(quoted)}`);
  }
  // FU golden: the block is byte-equal to the Console's (scripts/fixtures/teams-files-console-golden.json, from
  // mindstone-console's packages/api/src/files/context.ts at the ref the fixture records).
  same("FU", files.teamsAttachedDocumentsBlock(golden.files), golden.expected, `the attached documents block against the Console's (${golden._source.ref.slice(0, 8)})`);
  console.log("units ok");
  process.exit(0);
}

if (PHASE === "leak") {
  // FL: the download addresses and redirect queries carried MARK; nothing the gateway wrote holds it.
  const places = [join(LOG_DIR, "gateway.log"), join(LOG_DIR, "model-stub.jsonl"), ...walk(DATA)];
  const found = places.filter((path) => existsSync(path) && readFileSync(path).includes(MARK));
  same("FL", found.map((path) => path.replace(DATA, "<data>").replace(LOG_DIR, "<logs>")), [], "files holding a download address's or redirect's query");
  console.log("leak ok");
  process.exit(0);
}

const gw = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const UNSUPPORTED = gw.TEAMS_FILE_UNSUPPORTED_TEXT;
const UNAVAILABLE = gw.TEAMS_FILE_UNAVAILABLE_TEXT;
const sentList = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
const fileRequests = async () => (await (await fetch(`${STUB}/_test/file-requests`)).json()).requests;
const setFiles = async (map) => fetch(`${STUB}/_test/files`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ files: map }) });
const modelCalls = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((r) => r.role === "chat");
const auditLines = () => {
  const file = join(DATA, "admin", "audit.jsonl");
  return existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
};
const gatewayLog = () => readFileSync(join(LOG_DIR, "gateway.log"), "utf8");
const addr = (id, { tempauth = true } = {}) => `${STUB}/sharepoint/${encodeURIComponent(id)}${tempauth ? `?tempauth=${MARK}-${id}` : ""}`;
const attachment = (name, id, extra = {}) => ({ contentType: CT, name, content: { downloadUrl: addr(id, extra), uniqueId: randomUUID(), fileType: name.includes(".") ? name.split(".").pop() : undefined, ...(extra.content ?? {}) } });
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
/** Sends an activity; returns the reply texts that came back within the wait. */
async function send(row, act, { wait = 4_000 } = {}) {
  const before = (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).length;
  const res = await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${BASE}/api/messages`, activity: act, jwt: {} }) });
  const { status } = await res.json();
  if (status !== 200) F(row, `the gateway answered the activity ${status}`);
  const until = Date.now() + 30_000;
  while (Date.now() < until) {
    const replies = (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).slice(before);
    if (replies.length) {
      await sleep(wait > 0 ? 1_000 : 0);
      return (await sentList()).filter((entry) => entry.conversationId === act.conversation.id).slice(before).map((entry) => entry.body.text);
    }
    await sleep(150);
  }
  return [];
}
const dm = (name) => `a:dm-files-${name}`;
/** A refusal: the fixed line (with the file's name under auto), no model call, nothing stored. */
async function refused(row, act, constant, quoted, mark) {
  const calls = modelCalls().length;
  const replies = await send(row, act);
  same(row, replies, [quoted === undefined ? constant : `${constant} ("${quoted}")`], "the reply");
  same(row, modelCalls().length, calls, "model calls");
  if (mark) same(row, holding(mark).length, 0, `stored files holding ${mark}`);
}

if (PHASE === "main") {
  const TEXT = "# Notes\nF1-BODY line one\nline two\n";
  await setFiles({
    notes: { body: TEXT, contentType: "text/plain" },
    octet: { body: TEXT, contentType: "application/octet-stream" },
    big: { body: "x".repeat(files.TEAMS_FILE_MAX_BYTES + 1), contentType: "text/plain" },
    bignolength: { body: "x".repeat(files.TEAMS_FILE_MAX_BYTES + 1), contentType: "text/plain", length: "omit" },
    pdfbytes: { body: "%PDF", contentType: "application/pdf" },
    latin1: { bodyBase64: Buffer.from([0x63, 0x61, 0x66, 0xe9]).toString("base64"), contentType: "text/plain" },
    fails: { status: 500 },
    ...Object.fromEntries(["127.0.0.1:1", "10.0.0.5", "169.254.169.254", "168.63.129.16"].map((host, i) => [`private${i}`, { location: `https://${host}/latest?${MARK}` }])),
    tohttp: { location: `http://example.invalid/f?${MARK}` },
    ...Object.fromEntries([0, 1, 2, 3, 4].map((i) => [`five${i}`, { location: `${addr(`five${i + 1}`)}` }])),
    five5: { body: "FIVE-OK", contentType: "text/plain" },
    nul: { bodyBase64: Buffer.from("a\u0000b").toString("base64"), contentType: "text/plain" },
    empty: { body: "", contentType: "text/plain" },
    ...Object.fromEntries([0, 1, 2, 3, 4, 5].map((i) => [`six${i}`, { location: `${addr(`six${i + 1}`)}` }])),
    six6: { body: "SIX-OK", contentType: "text/plain" },
    small: { body: "small", contentType: "text/plain" },
  });
  const block = (name, text) => files.teamsAttachedDocumentsBlock([{ name, text }]);

  // F1: a text file in a 1:1 message reaches the turn in the Console's shape; a file-only message too.
  {
    const calls = modelCalls().length;
    const replies = await send("F1", activity(dm("f1"), "personal", "F1-MARK summarize", [attachment("notes.md", "notes")]));
    if (!replies.length || !String(replies[0]).startsWith("CHAT-REPLY-OK")) F("F1", `the reply: ${JSON.stringify(replies)}`);
    same("F1", modelCalls().length, calls + 1, "model calls");
    const prompt = modelCalls().at(-1).prompt ?? "";
    if (!prompt.includes(`${block("notes.md", TEXT)}\nF1-MARK summarize`)) F("F1", "the turn doesn't carry the file in the Console's shape before the message");
    if (holding("F1-BODY line one").length === 0) F("F1", "the file's text isn't stored with the message");
    const only = await send("F1", activity(dm("f1b"), "personal", undefined, [attachment("notes.txt", "octet")]));
    if (!only.length || !String(only[0]).startsWith("CHAT-REPLY-OK")) F("F1", `a file-only message's reply: ${JSON.stringify(only)}`);
    // The turn's text is the block and a line break (the Console's join with no message); the stored text is trimmed.
    const onlyPrompt = modelCalls().at(-1).prompt ?? "";
    if (!onlyPrompt.includes(block("notes.txt", TEXT))) F("F1", `a file-only message's turn doesn't carry the file: ${JSON.stringify(onlyPrompt.slice(-300))}`);
  }
  // F1e: an empty file is left out as the Console leaves it out; only an empty file and no text: the Console's
  // stand-in text, and the turn is answered.
  {
    const calls = modelCalls().length;
    const replies = await send("F1e", activity(dm("f1e"), "personal", "F1E-MARK hello", [attachment("empty.txt", "empty")]));
    if (!replies.length || !String(replies[0]).startsWith("CHAT-REPLY-OK")) F("F1e", `the reply: ${JSON.stringify(replies)}`);
    same("F1e", modelCalls().length, calls + 1, "model calls");
    const prompt = modelCalls().at(-1).prompt ?? "";
    if (!prompt.includes("F1E-MARK hello") || prompt.includes("empty.txt") || prompt.includes("Attached document(s)")) F("F1e", "the turn with an empty file isn't the message alone");
    const only = await send("F1e", activity(dm("f1e-only"), "personal", undefined, [attachment("empty.txt", "empty")]));
    if (!only.length || !String(only[0]).startsWith("CHAT-REPLY-OK")) F("F1e", `the reply to a message with only an empty file: ${JSON.stringify(only)}`);
    same("F1e", modelCalls().length, calls + 2, "model calls for a message with only an empty file");
    const onlyPrompt = modelCalls().at(-1).prompt ?? "";
    if (!onlyPrompt.includes(gw.TEAMS_ATTACHMENT_ONLY_TEXT) || onlyPrompt.includes("Attached document(s)")) F("F1e", "the turn for only an empty file isn't the Console's stand-in");
  }
  // F2: addresses refused without a request. The hosts are .invalid: a mutant that let one through can't reach a
  // real host (FU holds the SharePoint host rules on the parsed hostname, with no request). The http row is off the
  // SharePoint suffix too, so FU holds the https rule alone.
  {
    const requests = (await fileRequests()).length;
    for (const [i, url] of [`https://contoso.sharepoint.com.invalid/f?tempauth=${MARK}`, `http://contoso.sharepoint.com.invalid/f?tempauth=${MARK}`].entries()) {
      await refused("F2", activity(dm(`f2-${i}`), "personal", `F2-MARK-${i}`, [{ contentType: CT, name: "a.txt", content: { downloadUrl: url, fileType: "txt" } }]), UNAVAILABLE, "a.txt", `F2-MARK-${i}`);
    }
    await refused("F2", activity(dm("f2-n"), "personal", "F2-MARK-n", [attachment("a.txt", "small", { tempauth: false })]), UNAVAILABLE, "a.txt", "F2-MARK-n");
    same("F2", (await fileRequests()).length, requests, "file requests for refused addresses");
  }
  // F2r: a redirect to this machine, a private network or a metadata address: refused, said in the log. Loopback
  // stays first: under a mutant that skips the check its connection is refused and the row stops the run, so no
  // request ever goes to the private or metadata addresses after it.
  for (const i of [0, 1, 2, 3]) {
    const logBefore = gatewayLog().length;
    await refused("F2r", activity(dm(`f2r-${i}`), "personal", `F2R-MARK-${i}`, [attachment("a.txt", `private${i}`)]), UNAVAILABLE, "a.txt", `F2R-MARK-${i}`);
    if (!gatewayLog().slice(logBefore).includes("a redirect to this machine or a private or metadata address")) F("F2r", `redirect ${i}: the log doesn't say it was refused for its address`);
  }
  // F2s: a redirect to http.
  {
    const logBefore = gatewayLog().length;
    await refused("F2s", activity(dm("f2s"), "personal", "F2S-MARK", [attachment("a.txt", "tohttp")]), UNAVAILABLE, "a.txt", "F2S-MARK");
    if (!gatewayLog().slice(logBefore).includes("a redirect that isn't https")) F("F2s", "the log doesn't say the redirect wasn't https");
  }
  // F2t: five redirects are followed; a sixth is refused.
  {
    const ok = await send("F2t", activity(dm("f2t-5"), "personal", "F2T-FIVE", [attachment("a.txt", "five0")]));
    if (!ok.length || !String(ok[0]).startsWith("CHAT-REPLY-OK")) F("F2t", `five redirects: ${JSON.stringify(ok)}`);
    const logBefore = gatewayLog().length;
    await refused("F2t", activity(dm("f2t-6"), "personal", "F2T-SIX", [attachment("a.txt", "six0")]), UNAVAILABLE, "a.txt", "F2T-SIX");
    if (!gatewayLog().slice(logBefore).includes("too many redirects")) F("F2t", "the log doesn't say there were too many redirects");
  }
  // F3: over the size cap, by its length and with no length.
  await refused("F3", activity(dm("f3"), "personal", "F3-MARK", [attachment("big.txt", "big")]), UNSUPPORTED, "big.txt", "F3-MARK");
  await refused("F3", activity(dm("f3b"), "personal", "F3B-MARK", [attachment("big.txt", "bignolength")]), UNSUPPORTED, "big.txt", "F3B-MARK");
  // F4: an unsupported type: by extension (never fetched), and by the response's type.
  {
    const requests = (await fileRequests()).length;
    await refused("F4", activity(dm("f4"), "personal", "F4-MARK", [attachment("report.pdf", "pdfbytes")]), UNSUPPORTED, "report.pdf", "F4-MARK");
    same("F4", (await fileRequests()).length, requests, "file requests for a type that isn't read");
    await refused("F4", activity(dm("f4b"), "personal", "F4B-MARK", [attachment("report.txt", "pdfbytes")]), UNSUPPORTED, "report.txt", "F4B-MARK");
  }
  // F5: more than 5 files: refused, no name, none fetched.
  {
    const requests = (await fileRequests()).length;
    await refused("F5", activity(dm("f5"), "personal", "F5-MARK", [1, 2, 3, 4, 5, 6].map((i) => attachment(`s${i}.txt`, "small"))), UNSUPPORTED, undefined, "F5-MARK");
    same("F5", (await fileRequests()).length, requests, "file requests for a message with too many files");
  }
  // F6: not UTF-8.
  await refused("F6", activity(dm("f6"), "personal", "F6-MARK", [attachment("cafe.txt", "latin1")]), UNSUPPORTED, "cafe.txt", "F6-MARK");
  // F6: a NUL byte (valid UTF-8, but not text).
  await refused("F6", activity(dm("f6n"), "personal", "F6N-MARK", [attachment("nul.txt", "nul")]), UNSUPPORTED, "nul.txt", "F6N-MARK");
  // F7: a download that fails.
  await refused("F7", activity(dm("f7"), "personal", "F7-MARK", [attachment("a.txt", "fails")]), UNAVAILABLE, "a.txt", "F7-MARK");
  // M: two good files and a bad one between them: refused, naming the bad one.
  await refused("M", activity(dm("m"), "personal", "M-MARK", [attachment("good1.txt", "small"), attachment("bad.pdf", "pdfbytes"), attachment("good2.txt", "small")]), UNSUPPORTED, "bad.pdf", "M-MARK");
  // N: names, neutralized in the sent line.
  for (const [i, name] of ["[x](https://evil.test).pdf", "<b>a</b>.pdf", "**a**.pdf", "line1\nline2.pdf", `${"A".repeat(300)}.pdf`].entries()) {
    const quoted = files.teamsQuotedFileName(name);
    await refused("N", activity(dm(`n-${i}`), "personal", `N-MARK-${i}`, [{ contentType: CT, name, content: { downloadUrl: addr("pdfbytes"), fileType: "pdf" } }]), UNSUPPORTED, quoted, `N-MARK-${i}`);
    if (/[[\]<>*\n]|https:\/\//.test(quoted) || [...quoted].length > 100) F("N", `the name ${JSON.stringify(name)} was sent as ${JSON.stringify(quoted)}`);
  }
  // F9: a file in a group chat is never fetched; the message is answered as before.
  {
    const requests = (await fileRequests()).length;
    const mention = { entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT_ID, name: "MindStone" } }] };
    const replies = await send("F9", activity("19:group-files@thread.v2", "groupChat", "<at>MindStone</at> F9-MARK", [attachment("a.txt", "small")], mention));
    if (!replies.length || !String(replies[0]).startsWith("CHAT-REPLY-OK")) F("F9", `the reply: ${JSON.stringify(replies)}`);
    same("F9", (await fileRequests()).length, requests, "file requests for a group chat's file");
  }
  // FS (#837): this gateway's credential is a client secret, so it never asks for a file token: no download in this
  // phase carried an Authorization header, every token request was for the Bot Framework scope, and a file at an
  // address with no tempauth is refused without a token request or a download.
  {
    const tokenAsks = async () => (await (await fetch(`${STUB}/_test/token-requests`)).json()).requests;
    const asksBefore = (await tokenAsks()).length;
    const requests = (await fileRequests()).length;
    await refused("FS", activity(dm("fs"), "personal", "FS-MARK hello", [attachment("fs.txt", "small", { tempauth: false })]), UNAVAILABLE, "fs.txt", "FS-MARK");
    same("FS", (await fileRequests()).length, requests, "file requests for an address with no tempauth");
    const asks = await tokenAsks();
    if (asks.length < 1) F("FS", "the stub recorded no token request at all, so the scope check below would prove nothing");
    same("FS", asks.filter((r) => r.scope !== "https://api.botframework.com/.default").length, 0, "token requests for a scope other than Bot Framework's");
    same("FS", asks.slice(asksBefore).length, asks.slice(asksBefore).filter((r) => r.outcome === "bot").length, "token requests during the refusal that weren't for the bot token");
    same("FS", (await fileRequests()).filter((r) => r.authorization !== null).length, 0, "file requests with an Authorization header");
  }
  console.log("main ok");
} else if (PHASE === "approval") {
  await setFiles({ pdfbytes: { body: "%PDF", contentType: "application/pdf" }, fails: { status: 500 } });
  // F8: the exact constant alone, audited by id.
  const before = auditLines().length;
  await refused("F8", activity(dm("f8a"), "personal", "F8-MARK-A", [attachment("report.pdf", "pdfbytes")]), UNSUPPORTED, undefined, "F8-MARK-A");
  await refused("F8", activity(dm("f8b"), "personal", "F8-MARK-B", [attachment("a.txt", "fails")]), UNAVAILABLE, undefined, "F8-MARK-B");
  same("F8", auditLines().slice(before).filter((line) => line.action === "connector_notice_unreviewed").map((line) => [line.notice, line.conversation]), [["teams_file_unsupported", dm("f8a")], ["teams_file_unavailable", dm("f8b")]], "the unreviewed-send audit lines");
  same("F8", [
    gw.unreviewedNoticeAllowed("teams_file_unsupported", UNSUPPORTED),
    gw.unreviewedNoticeAllowed("teams_file_unavailable", UNAVAILABLE),
    gw.unreviewedNoticeAllowed("teams_file_unsupported", `${UNSUPPORTED} ("report.pdf")`),
    gw.unreviewedNoticeAllowed("teams_file_unavailable", UNSUPPORTED),
  ], [true, true, false, false], "what may go out without review under the file ids");
  console.log("approval ok");
} else if (PHASE === "classification") {
  await setFiles({ ssn: { body: "Employee SSN 536-90-4399.\n", contentType: "text/plain" } });
  // C: the file's text is classified as the message is.
  await send("C", activity(dm("c"), "personal", "C-MARK please check", [attachment("hr.txt", "ssn")]));
  const entries = walk(DATA).filter((path) => path.endsWith(".jsonl")).flatMap((path) => readFileSync(path, "utf8").split("\n").filter((line) => line.includes("C-MARK"))).map((line) => {
    try {
      return JSON.parse(line);
    } catch {
      return {};
    }
  }).filter((entry) => entry.role === "user");
  same("C", entries.map((entry) => entry.classification?.level), ["confidential"], "the stored message's classification level");
  console.log("classification ok");
} else {
  F("phase", `unknown phase ${PHASE}`);
}
