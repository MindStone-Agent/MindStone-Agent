// The checks of scripts/smoke-user-agent-kb-reembed.sh (#767), against the gateway it started. Run by that script only.
import { createHash } from "node:crypto";
import { chmodSync, existsSync, lstatSync, readdirSync, readFileSync, readlinkSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";

const D = process.env.DATA;
const BASE = process.env.BASE;
const STUB = process.env.STUB;
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const { privateKey } = JSON.parse(process.env.UKR_IDENTITY_KEYS);
const keepGoing = process.env.SMOKE_KEEP_GOING === "1";
const failures = [];
const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  if (!keepGoing) process.exit(1);
  failures.push(`${row}: ${what}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
// Folder modes a row takes away, put back however the checks end: F exits inside a row's try, where its finally never
// runs, and the smoke's clean-up can't remove a folder left at mode 000.
const restoreModes = new Map();
process.on("exit", () => {
  for (const [path, mode] of restoreModes) {
    try { chmodSync(path, mode); } catch { /* gone */ }
  }
});
const waitFor = async (check, ms, step = 250) => {
  const until = Date.now() + ms;
  for (;;) {
    if (await check()) return true;
    if (Date.now() >= until) return false;
    await sleep(step);
  }
};

// --- the stores and what is in them ---
const STORES = {
  "ua-a1": { name: "Atlas", mark: "MARK-A1", owner: "user-one", question: "kitchen flour loaves?" },
  "ua-a2": { name: "Beacon", mark: "MARK-A2", owner: "user-one" },
  "ua-a3": { name: "Cinder", mark: "MARK-A3", owner: "user-one" },
  "ua-a4": { name: "Ember", mark: "MARK-A4-OWN", owner: "user-one", question: "orchestra cello?" },
  "ua-b1": { name: "Delta", mark: "MARK-B1", owner: "user-two", question: "vessel mast harbor?" },
  "ua-a5": { name: "Flint", mark: "MARK-A5", owner: "user-one" },
};
const storeDir = (id) => join(D, "agents", id, "knowledgebases");
const installDir = join(D, "knowledgebases");
const kbFolders = () => [...Object.keys(STORES).map((id) => [id, storeDir(id)]), ["the install", installDir]];
/**
 * Every file under a folder, links not followed: its bytes' sha256, or the link's target. A vectors file's temporary
 * copy (`.vectors.json.<pid>.<time>.tmp`, there only while writeKbVectors moves it into place) is skipped: it can go
 * between the listing and the read.
 */
const tree = (dir) => {
  const out = {};
  const walk = (at) => {
    let entries;
    try { entries = readdirSync(at, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      if (/^\.vectors\.json\..*\.tmp$/.test(entry.name)) continue;
      const path = join(at, entry.name);
      const stat = lstatSync(path);
      if (stat.isSymbolicLink()) out[relative(dir, path)] = `link:${readlinkSync(path)}`;
      else if (stat.isDirectory()) walk(path);
      else out[relative(dir, path)] = createHash("sha256").update(readFileSync(path)).digest("hex");
    }
  };
  walk(dir);
  return out;
};
const snapshot = () => Object.fromEntries(kbFolders().map(([id, dir]) => [id, JSON.stringify(tree(dir))]));
const changedSince = (before) => kbFolders().map(([id]) => id).filter((id) => snapshot()[id] !== before[id]);
const vectorsOf = (dir, kb = "documents") => {
  try { return JSON.parse(readFileSync(join(dir, kb, "vectors.json"), "utf8")); } catch { return undefined; }
};
const modelOf = (dir, kb = "documents") => vectorsOf(dir, kb)?.model;
const boundToOwnIndex = (dir, kb = "documents") => {
  const vectors = vectorsOf(dir, kb);
  if (!vectors) return false;
  const index = readFileSync(join(dir, kb, "index.json"));
  return vectors.indexSha256 === createHash("sha256").update(index).digest("hex");
};

// --- the stub embedder ---
const stub = async (path, body) => (await fetch(STUB + path, { method: "POST", body: JSON.stringify(body ?? {}) })).json();
const sentTexts = async () => (await (await fetch(`${STUB}/_test/state`)).json()).requests.flatMap((request) => request.input);

// --- config, read by the gateway per request ---
const config = (edit) => {
  const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
  edit(c);
  writeFileSync(process.env.CONFIG, JSON.stringify(c, null, 2) + "\n");
};

// --- turns ---
const auth = { authorization: `Bearer ${process.env.UKR_GATEWAY_TOKEN}`, "content-type": "application/json" };
const signFor = (method, target, bodyText, headers) => {
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
  if (Object.keys(identity).length === 0) return headers;
  const scope = target === "/v1/chat/completions" ? { scope: "chat", model: JSON.parse(bodyText).model ?? null } : { scope: "request", method, target, body: bodyText ?? null };
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, ...scope }) };
};
let conversation = 0;
const userTurn = async (row, id, text) => {
  conversation += 1;
  const body = JSON.stringify({ model: `mindstone/${id}`, messages: [{ role: "user", content: text }] });
  const res = await fetch(`${BASE}/v1/chat/completions`, { method: "POST", headers: signFor("POST", "/v1/chat/completions", body, { ...auth, "x-mindstone-user-role": "user", "x-mindstone-user-id": STORES[id].owner, "x-mindstone-conversation-id": `c${conversation}` }), body });
  if (res.status !== 200) F(row, `control: ${STORES[id].name}'s turn was not answered: ${res.status} ${(await res.text()).slice(0, 200)}`);
  else await res.text();
};
const ownerTurn = async (row, text) => {
  const res = await fetch(`${BASE}/chat/send`, { method: "POST", headers: auth, body: JSON.stringify({ text }) });
  if (res.status !== 200) F(row, `control: the owner's turn was not answered: ${res.status} ${(await res.text()).slice(0, 200)}`);
  else await res.text();
};
/** The KB hits of the latest turn whose recall query was this text, as { title, recallMode }. */
const hitsFor = (query) => {
  const files = [];
  const walk = (dir) => { for (const entry of readdirSync(dir, { withFileTypes: true })) { const path = join(dir, entry.name); if (entry.isDirectory()) walk(path); else if (entry.name.endsWith(".jsonl")) files.push(path); } };
  walk(D);
  let last;
  for (const file of files) for (const line of readFileSync(file, "utf8").split("\n")) {
    if (!line.includes("memory_recall_injected")) continue;
    const entry = JSON.parse(line);
    if (entry.metadata?.event === "memory_recall_injected" && entry.metadata.query === query) last = entry;
  }
  return (last?.metadata?.hits ?? []).map((hit) => ({ title: String(hit.title ?? ""), id: String(hit.id ?? ""), recallMode: hit.recallMode ?? "lexical" }));
};
/** Whether a turn on this question recalled the document titled `title` by meaning. */
const recalledByMeaning = (query, title) => hitsFor(query).some((hit) => hit.title.toLowerCase().includes(title) && hit.recallMode !== "lexical");

// --- the Admin ---
const adminHeaders = { ...auth, "x-mindstone-admin-token": process.env.UKR_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" };
/** An Admin request, signed as the Console signs it. */
const adminFetch = (method, target, body) => fetch(`${BASE}${target}`, { method, headers: signFor(method, target, body ?? null, adminHeaders), ...(body !== undefined ? { body } : {}) });
const answers = [];
const doctorCheck = async (row) => {
  const res = await adminFetch("GET", "/admin/doctor");
  const text = await res.text();
  answers.push(text);
  let check;
  try { check = JSON.parse(text).report?.checks?.find((entry) => entry.id === "knowledgebases.userAgents.vectors"); } catch { /* below */ }
  if (!check) F(row, `the doctor has no check of User agents' Documents knowledge bases (${res.status})`);
  // Its own check only: the doctor's line for folders a removal left (not a User's agent any more) names those by id.
  answers.pop();
  answers.push(JSON.stringify(check ?? {}));
  return { check: check ?? { title: "", severity: "" }, text: JSON.stringify(check ?? {}) };
};
const count = (title, what) => Number(new RegExp(`(\\d+) ${what}`).exec(title)?.[1] ?? NaN);

const USERS = ["ua-a1", "ua-a2", "ua-a4", "ua-b1", "ua-a5"];

// U0: with m1, everything current.
for (const id of USERS) if (modelOf(storeDir(id)) !== "m1") F("U0", `control: ${STORES[id].name}'s vectors were not made with m1`);
{
  const { check } = await doctorCheck("U0");
  if (count(check.title, "current") !== 5 || count(check.title, "can't be read") !== 1 || count(check.title, "waiting") !== 0) F("U0", `the doctor counts with m1: ${check.title}`);
  await userTurn("U0", "ua-a1", STORES["ua-a1"].question);
  if (!recalledByMeaning(STORES["ua-a1"].question, "atlas")) F("U0", `control: Atlas did not recall its own document by meaning with m1: ${JSON.stringify(hitsFor(STORES["ua-a1"].question))}`);
  console.log("U0 ok");
}

// U1: the embedder changes to m2; the doctor counts the User stores waiting. A job reads the config when it starts, so
// the jobs U0's chat queued (with nothing to do for m1) end first.
await sleep(1500);
config((c) => { c.memory.embeddingProvider = "ollama:m2"; });
await stub("/_test/clear");
const atM2 = snapshot();
{
  const { check, text } = await doctorCheck("U1");
  if (count(check.title, "waiting to be embedded again") !== 5) F("U1", `the doctor does not count the five User stores waiting to be embedded again: ${check.title}`);
  if (count(check.title, "can't be read") !== 1) F("U1", `the doctor does not count Cinder's store, a link in it, as one that can't be read: ${check.title}`);
  if (check.severity !== "warn") F("U1", `the doctor's check of waiting stores is not a warning: ${check.severity}`);
  if (/ua-[a-z0-9]/.test(text)) F("U1", "the doctor's answer names a User agent's id");
  console.log("U1 ok");
}

// U2: a User agent's own chat embeds its own store again, and only its own.
{
  const before = snapshot();
  await userTurn("U2", "ua-b1", "anything new?");
  await waitFor(() => changedSince(before).length > 0 && modelOf(storeDir("ua-b1")) === "m2", 20_000);
  await sleep(500);
  const others = changedSince(before).filter((id) => id !== "ua-b1");
  if (others.length) F("U2", `a User agent's own chat changed another store's knowledge base files: ${others.join(", ")}`);
  if (modelOf(storeDir("ua-b1")) !== "m2") F("U2", `User two's agent's Documents was not embedded again after its own chat (its vectors say ${modelOf(storeDir("ua-b1"))})`);
  const texts = await sentTexts();
  const foreign = Object.entries(STORES).filter(([id]) => id !== "ua-b1").map(([, store]) => store.mark).filter((mark) => texts.some((text) => text.includes(mark)));
  if (foreign.length) F("U2", `a User agent's own chat sent another store's text to the embedder: ${foreign.join(", ")}`);
  if (!boundToOwnIndex(storeDir("ua-b1"))) F("U2", "Delta's vectors are not bound to its own index");
  if (existsSync(join(storeDir("ua-b1"), "documents", "reembed.json"))) F("U2", "Delta's re-embed state was left after it was embedded again");
  await userTurn("U2", "ua-b1", STORES["ua-b1"].question);
  if (!recalledByMeaning(STORES["ua-b1"].question, "delta")) F("U2", `Delta did not recall its own document by meaning after the change: ${JSON.stringify(hitsFor(STORES["ua-b1"].question))}`);
  console.log("U2 ok");
}

// U3: the install's Documents being indexed never holds a User store's re-embed back.
{
  await stub("/_test/set", { slow: { text: "MARK-INSTALL-SLOW", ms: 9000 } });
  const upload = JSON.stringify({ kind: "document", title: "install-slow.md", content: "# Slow notes\n\nThe lantern is slow. MARK-INSTALL-SLOW\n" });
  const res = await adminFetch("POST", "/admin/knowledgebases/documents/sources", upload);
  if (res.status >= 300) F("U3", `control: the Admin's upload to the install's Documents was refused: ${res.status} ${(await res.text()).slice(0, 200)}`);
  if (!(await waitFor(async () => (await sentTexts()).some((text) => text.includes("MARK-INSTALL-SLOW")), 10_000))) F("U3", "control: the install's Documents index never reached the embedder");
  const started = Date.now();
  await userTurn("U3", "ua-a1", "anything new?");
  await waitFor(() => modelOf(storeDir("ua-a1")) === "m2", 6_000);
  if (Date.now() - started > 8_500) F("U3", "control: the check ran after the install's Documents index had finished");
  if (modelOf(storeDir("ua-a1")) !== "m2") F("U3", "a User store's re-embed was held back while the install's Documents was being indexed (another store's in-flight key)");
  await waitFor(() => modelOf(installDir) === "m2", 15_000);
  await stub("/_test/set", { slow: null });
  await userTurn("U3", "ua-a1", STORES["ua-a1"].question);
  if (!recalledByMeaning(STORES["ua-a1"].question, "atlas")) F("U3", `Atlas did not recall its own document by meaning after the change: ${JSON.stringify(hitsFor(STORES["ua-a1"].question))}`);
  console.log("U3 ok");
}

// U4: a removal marked while a User store is embedded again stops the run.
{
  await stub("/_test/set", { slow: { text: "MARK-A5", ms: 800 } });
  const before = JSON.stringify(tree(storeDir("ua-a5")));
  await userTurn("U4", "ua-a5", "anything new?");
  if (!(await waitFor(async () => (await sentTexts()).some((text) => text.includes("MARK-A5")), 10_000))) F("U4", "control: Flint's re-embed never reached the embedder");
  const index = JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
  index.agents = index.agents.map((agent) => (agent.id === "ua-a5" ? { ...agent, removed: true } : agent));
  writeFileSync(join(D, "agents", "index.json"), JSON.stringify(index));
  await sleep(8 * 800 + 2000);
  await stub("/_test/set", { slow: null });
  if (JSON.stringify(tree(storeDir("ua-a5"))) !== before) F("U4", "the re-embed went on writing into a removed agent's store");
  const sent = (await sentTexts()).filter((text) => text.includes("MARK-A5")).length;
  if (sent >= 8) F("U4", `the re-embed sent all ${sent} of a removed agent's entries`);
  console.log("U4 ok");
}

// U5: an owner's chat with the install's Auto Recall off still embeds User stores again, each in its own job.
{
  config((c) => { c.memory.autoRecall = false; });
  const garageBefore = JSON.stringify(tree(join(installDir, "garage")));
  for (let turn = 0; turn < 6 && !(modelOf(storeDir("ua-a2")) === "m2" && modelOf(storeDir("ua-a4")) === "m2"); turn += 1) {
    const want = modelOf(storeDir("ua-a2")) === "m2" ? "ua-a4" : "ua-a2";
    await ownerTurn("U5", "anything new?");
    await waitFor(() => modelOf(storeDir(want)) === "m2", 8_000);
  }
  if (modelOf(storeDir("ua-a2")) !== "m2") F("U5", "Beacon's Documents (Ranked Recall off) was not embedded again by owners' chats with the install's Auto Recall off");
  if (modelOf(storeDir("ua-a4")) !== "m2") F("U5", "a store after one that can't be read (Ember, after Cinder) was not embedded again");
  if (JSON.stringify(tree(join(installDir, "garage"))) !== garageBefore) F("U5", "an install KB was embedded again with the install's Auto Recall off");
  if (JSON.stringify(tree(storeDir("ua-a3"))) !== atM2["ua-a3"]) F("U5", "Cinder's knowledge base, with a link in it, was embedded again");
  console.log("U5 ok");
}

// U6: only the entries a User turn may read are sent to the embedder.
{
  const texts = await sentTexts();
  for (const [mark, what] of [["MARK-A4-FOLDER", "a folder source's"], ["MARK-A4-URL", "a URL source's"], ["MARK-A4-LINKED", "a source file's that is a link"], ["MARK-A4-REMOVED", "a removed document's"]]) {
    if (texts.some((text) => text.includes(mark))) F("U6", `the re-embed sent ${what} text (${mark})`);
  }
  if (!texts.some((text) => text.includes("MARK-A4-OWN"))) F("U6", "control: Ember's own document was not sent to the embedder");
  await userTurn("U6", "ua-a4", STORES["ua-a4"].question);
  if (!recalledByMeaning(STORES["ua-a4"].question, "ember")) F("U6", `Ember did not recall its own document by meaning after the change: ${JSON.stringify(hitsFor(STORES["ua-a4"].question))}`);
  console.log("U6 ok");
}

// U7: the install's own KBs, with its Auto Recall on again, as before.
{
  config((c) => { c.memory.autoRecall = true; });
  for (let turn = 0; turn < 4 && modelOf(installDir, "garage") !== "m2"; turn += 1) {
    await ownerTurn("U7", "anything new?");
    await waitFor(() => modelOf(installDir, "garage") === "m2", 8_000);
  }
  if (modelOf(installDir, "garage") !== "m2") F("U7", "the install's garage KB was not embedded again after an owner's chat");
  await ownerTurn("U7", "automobile wheels servicing cadence?");
  if (!hitsFor("automobile wheels servicing cadence?").some((hit) => hit.id.startsWith("kb:garage") && hit.recallMode !== "lexical")) F("U7", `the owner did not recall the install's garage KB by meaning: ${JSON.stringify(hitsFor("automobile wheels servicing cadence?"))}`);
  const { check } = await doctorCheck("U7");
  if (count(check.title, "waiting to be embedded again") !== 0 || count(check.title, "current") !== 4) F("U7", `the doctor after the re-embed: ${check.title}`);
  for (const id of ["ua-a1", "ua-a2", "ua-a4", "ua-b1"]) if (!boundToOwnIndex(storeDir(id))) F("U7", `${STORES[id].name}'s vectors are not bound to its own index`);
  console.log("U7 ok");
}

// U8: the re-embed's own refusals, on core directly.
if (typeof core.userAgentKnowledgebaseTargets !== "function" || typeof core.userAgentKbJobKey !== "function") {
  F("U8", "this build has no User agent knowledge base targets or in-flight key to check");
} else {
  const cfg = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
  const seen = [];
  const m9 = { id: "ollama", model: "m9", embedTexts: async (texts) => { seen.push(...texts); return texts.map(() => [1, 0, 0]); } };
  const [atlas] = core.userAgentKnowledgebaseTargets(cfg, { agentId: "ua-a1" }).targets;
  const delta = storeDir("ua-b1");
  const deltaBefore = JSON.stringify(tree(delta));
  if (!atlas) F("U8", "control: no target for Atlas");
  const refused = async (label, kbDirs) => {
    let threw = false;
    try { await core.reembedStaleKnowledgebase({ kbDirs, embedder: m9 }); } catch (error) { threw = error instanceof TypeError; }
    if (!threw) F("U8", `the re-embed took ${label}`);
  };
  await refused("a User agent's target it didn't make (a copy pointing at another store)", [{ dir: delta, store: { ...atlas, dir: delta, agentRoot: join(D, "agents", "ua-b1") } }]);
  await refused("another store's folder with a User agent's target", [{ dir: delta, store: atlas }]);
  // A link swapped in for Atlas's knowledge bases folder after its store was resolved.
  renameSync(storeDir("ua-a1"), `${storeDir("ua-a1")}.real`);
  symlinkSync(delta, storeDir("ua-a1"));
  try {
    const result = await core.reembedStaleKnowledgebase({ kbDirs: [{ dir: atlas.dir, store: atlas }], embedder: m9 });
    if (result.reembedded || seen.length) F("U8", "the re-embed followed a link swapped in for a User agent's knowledge bases folder after its store was resolved");
  } finally {
    rmSync(storeDir("ua-a1"));
    renameSync(`${storeDir("ua-a1")}.real`, storeDir("ua-a1"));
  }
  if (JSON.stringify(tree(delta)) !== deltaBefore) F("U8", "another store's files changed when a User agent's target was refused");
  const keys = new Set([core.userAgentKbJobKey("ua-a1", "documents"), core.userAgentKbJobKey("ua-b1", "documents"), ":shared/documents", "house/documents"]);
  if (keys.size !== 4) F("U8", "a User store's in-flight key is the same as another store's or the install's");
  console.log("U8 ok");
}

// U16 to U18: one job per scope, at most two at once, the others queued first in first out, and a scope queued or
// running is never queued again.
const stubState = async () => (await fetch(`${STUB}/_test/state`)).json();
/**
 * Waits until the stub has had no new knowledge base request (one holding a seeded MARK- text) and none open for `ms`,
 * at most `within`. Other requests (a turn's recall query, its memory index) don't count: they aren't a job's.
 */
const stubQuiet = async (ms, within) => {
  const until = Date.now() + within;
  let last = -1;
  let since = Date.now();
  while (Date.now() < until) {
    const requests = (await stubState()).requests.filter((request) => request.input.some((text) => /MARK-/.test(text)));
    if (requests.length !== last || requests.some((request) => request.end === undefined)) {
      last = requests.length;
      since = Date.now();
    } else if (Date.now() - since >= ms) return true;
    await sleep(250);
  }
  return false;
};
const installAt = (model) => [modelOf(installDir), modelOf(installDir, "garage")].filter((value) => value === model).length;
{
  // Flint listed again: its folder is as U4 left it, embedded with m1.
  const index = JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
  index.agents = index.agents.map((agent) => {
    if (agent.id !== "ua-a5") return agent;
    const { removed: _removed, ...listed } = agent;
    return listed;
  });
  writeFileSync(join(D, "agents", "index.json"), JSON.stringify(index));
  config((c) => { c.memory.embeddingProvider = "ollama:m5"; });
  await stub("/_test/clear");
  // Every request answered after 400 ms, the install's after 2.5 s, so its job still runs at the second chat, and
  // Flint's (eight entries) after 1.5 s, so a second job for its scope, queued at the second chat while its first is
  // still queued, would start while its first runs and send its entries again.
  await stub("/_test/set", { delay: 400, slow: [{ text: "MARK-INSTALL", ms: 2500 }, { text: "MARK-A5", ms: 1500 }] });
  const users = ["ua-a1", "ua-a2", "ua-a4", "ua-b1", "ua-a5"];
  const done = () => users.every((id) => modelOf(storeDir(id)) === "m5") && installAt("m5") >= 1;
  await ownerTurn("U16", "anything new?");
  await sleep(300);
  await ownerTurn("U18", "anything new?");
  await waitFor(done, 60_000);
  if (!(await stubQuiet(4000, 30_000))) F("U16", "control: the stub embedder never went quiet after the jobs");
  const { requests } = await stubState();
  await stub("/_test/set", { delay: 0, slow: null });
  const left = users.filter((id) => modelOf(storeDir(id)) !== "m5").map((id) => STORES[id].name);
  if (installAt("m5") < 1) left.unshift("the install");
  if (left.length) F("U16", `a queued job never ran: ${left.join(", ")} not embedded again with m5`);
  // Each scope's job, from its first request to its last answer, by the text it sent.
  // The install's two KBs apart: a second install job (U18's failure) would be a job of its own.
  const marks = { "the install's documents": /MARK-INSTALL-(DOCS|SLOW)/, "the install's garage": /MARK-INSTALL-GARAGE/, ...Object.fromEntries(users.map((id) => [STORES[id].name, new RegExp(STORES[id].mark)])) };
  const spans = [];
  for (const [scope, mark] of Object.entries(marks)) {
    const own = requests.filter((request) => request.input.some((text) => mark.test(text)));
    if (own.length) spans.push({ scope, from: Math.min(...own.map((request) => request.t)), to: Math.max(...own.map((request) => request.end)) });
  }
  let most = 0;
  for (const span of spans) most = Math.max(most, spans.filter((other) => other.from <= span.from && span.from < other.to).length);
  if (spans.length < 6) F("U17", `control: not every scope's job reached the embedder: ${spans.map((span) => span.scope).join(", ")}`);
  if (most > 2) F("U17", `more than two re-embed jobs were in flight at once: ${most}`);
  if (most < 2) F("U17", "control: the jobs never ran two at once");
  // A second job for a scope (queued again while its first was queued or running) sends an entry its first job sent
  // again, if both run at once, or embeds the install's second KB, if it runs after.
  const sentOf = new Map();
  for (const request of requests) for (const text of request.input) if (/MARK-/.test(text)) sentOf.set(text, (sentOf.get(text) ?? 0) + 1);
  const twice = [...sentOf.values()].filter((sent) => sent > 1).length;
  if (installAt("m5") !== 1 || twice > 0) F("U18", `a second owner's chat queued a second job for a scope already queued or running: ${twice} entries sent twice, ${installAt("m5")} of the install's knowledge bases embedded again`);
  await ownerTurn("U18", "anything new?");
  await waitFor(() => installAt("m5") === 2, 8_000);
  if (installAt("m5") !== 2) F("U18", "control: the install's second knowledge base was not embedded again by the next owner's chat");
  console.log("U16 ok");
  console.log("U17 ok");
  console.log("U18 ok");
}

// U19, U20: while a User agent's own job runs, an owner's chat that ends starts the install's job and the other
// stores' jobs, without waiting for it.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m6"; });
  await stub("/_test/clear");
  await stub("/_test/set", { slow: { text: "MARK-B1", ms: 10_000 } });
  await userTurn("U19", "ua-b1", "anything new?");
  if (!(await waitFor(async () => (await sentTexts()).some((text) => text.includes("MARK-B1")), 10_000))) F("U19", "control: Delta's own job never reached the embedder");
  const heldFrom = Date.now();
  await ownerTurn("U19", "anything new?");
  const others = ["ua-a1", "ua-a2", "ua-a4", "ua-a5"];
  await waitFor(() => installAt("m6") >= 1 && others.every((id) => modelOf(storeDir(id)) === "m6"), 7_000);
  if (modelOf(storeDir("ua-b1")) === "m6" || Date.now() - heldFrom > 9_500) F("U19", "control: Delta's own job had finished before the check");
  if (installAt("m6") < 1) F("U19", "an owner's chat that ended while a User agent's own job ran did not embed the install's knowledge bases again until that job finished");
  const waiting = others.filter((id) => modelOf(storeDir(id)) !== "m6").map((id) => STORES[id].name);
  if (waiting.length) F("U20", `an owner's chat that ended while a User agent's own job ran did not embed the other User stores again until that job finished: ${waiting.join(", ")}`);
  await waitFor(() => modelOf(storeDir("ua-b1")) === "m6", 15_000);
  await stub("/_test/set", { slow: null });
  if (modelOf(storeDir("ua-b1")) !== "m6") F("U20", "control: Delta's own job did not finish");
  console.log("U19 ok");
  console.log("U20 ok");
}

// U21: while another store's job runs, a User agent's own chat embeds its own store again without waiting for it.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m7"; });
  await stub("/_test/clear");
  await stub("/_test/set", { slow: { text: "MARK-A1", ms: 10_000 } });
  await userTurn("U21", "ua-a1", "anything new?");
  if (!(await waitFor(async () => (await sentTexts()).some((text) => text.includes("MARK-A1")), 10_000))) F("U21", "control: Atlas's own job never reached the embedder");
  const heldFrom = Date.now();
  await userTurn("U21", "ua-b1", "anything new?");
  await waitFor(() => modelOf(storeDir("ua-b1")) === "m7", 7_000);
  if (modelOf(storeDir("ua-a1")) === "m7" || Date.now() - heldFrom > 9_500) F("U21", "control: Atlas's own job had finished before the check");
  if (modelOf(storeDir("ua-b1")) !== "m7") F("U21", "a User agent's own chat that ended while another store's job ran did not embed its own store again until that job finished");
  await waitFor(() => modelOf(storeDir("ua-a1")) === "m7", 15_000);
  await stub("/_test/set", { slow: null });
  console.log("U21 ok");
}

// U9: given up for m3; the doctor counts them, the Admin's retry clears them.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m3"; });
  // A real failure first, for U11: the stub refuses Atlas's and Beacon's text for one owner chat (each store's job
  // runs on that chat, so both stay waiting for the given-up states below), with the install's Auto Recall off for that
  // chat so the install's KBs are still stale for U10.
  config((c) => { c.memory.autoRecall = false; });
  await stub("/_test/set", { refuse: ["MARK-A1", "MARK-A2"] });
  await ownerTurn("U9", "anything new?");
  const failedOnce = await waitFor(() => {
    try { return JSON.parse(readFileSync(join(storeDir("ua-a1"), "documents", "reembed.json"), "utf8")).failures === 1; } catch { return false; }
  }, 10_000);
  await sleep(500);
  await stub("/_test/set", { refuse: null });
  config((c) => { c.memory.autoRecall = true; });
  if (!failedOnce) F("U9", "control: the embedder's refusal of Atlas's text left no counted failure");
  const gaveUp = { version: 1, spec: core.memoryEmbeddingSpec({ id: "ollama", model: "m3" }), failures: 5, gaveUp: true, reason: "the embedder failed; run `mindstone doctor` to check it", updatedAt: new Date().toISOString() };
  // As five counted failures leave it (the counting itself is smoke:kb-embeddings's).
  for (const id of ["ua-a1", "ua-a2"]) writeFileSync(join(storeDir(id), "documents", "reembed.json"), JSON.stringify(gaveUp));
  const { check } = await doctorCheck("U9");
  if (count(check.title, "given up after 5 failures") !== 2) F("U9", `the doctor does not count the two given-up stores: ${check.title}`);
  const unsigned = await fetch(`${BASE}/admin/user-agents/knowledgebases/reembed`, { method: "POST", headers: { "content-type": "application/json" }, body: "{}" });
  const asUser = await fetch(`${BASE}/admin/user-agents/knowledgebases/reembed`, { method: "POST", headers: signFor("POST", "/admin/user-agents/knowledgebases/reembed", "{}", { ...auth, "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one" }), body: "{}" });
  if (unsigned.status < 400 || asUser.status < 400) F("U9", `the retry for User agents answered a caller who isn't the Admin: ${unsigned.status}, ${asUser.status}`);
  const named = await adminFetch("POST", "/admin/user-agents/knowledgebases/reembed", JSON.stringify({ agent: "ua-a1" }));
  answers.push(await named.text());
  if (named.status !== 400) F("U9", `the retry for User agents took a field: ${named.status}`);
  const res = await adminFetch("POST", "/admin/user-agents/knowledgebases/reembed", "{}");
  const text = await res.text();
  answers.push(text);
  const answer = JSON.parse(text);
  if (answer.reset === 0) F("U9", `the Admin's retry reset no User agent's knowledge base: ${text}`);
  for (const id of ["ua-a1", "ua-a2"]) if (existsSync(join(storeDir(id), "documents", "reembed.json"))) F("U9", `the Admin's retry left the given-up state of ${STORES[id].name}'s knowledge base`);
  if (JSON.stringify(Object.keys(answer).sort()) !== JSON.stringify(["failed", "ok", "reset"]) || answer.reset !== 2 || answer.failed !== 0) F("U9", `the retry's answer is not the two counts: ${text}`);
  const after = await doctorCheck("U9");
  if (count(after.check.title, "given up after 5 failures") !== 0) F("U9", `the doctor still counts given-up stores after the retry: ${after.check.title}`);
  console.log("U9 ok");
}

// U10: Users' agents off, then on again.
{
  config((c) => { c.multiUser.enabled = false; });
  const before = snapshot();
  for (let turn = 0; turn < 5 && !(modelOf(installDir, "garage") === "m3" && modelOf(installDir) === "m3"); turn += 1) {
    await ownerTurn("U10", "anything new?");
    await waitFor(() => modelOf(installDir, "garage") === "m3" && modelOf(installDir) === "m3", 6_000);
  }
  // One more: the scan that finds nothing stale, which starts the pause.
  await ownerTurn("U10", "anything new?");
  await sleep(2000);
  if (modelOf(installDir, "garage") !== "m3") F("U10", "control: the install's KBs were not embedded again with Users' agents off");
  const touched = changedSince(before).filter((id) => id !== "the install");
  if (touched.length) F("U10", `with Users' agents off an owner's chat changed User stores: ${touched.join(", ")}`);
  config((c) => { c.multiUser.enabled = true; });
  await ownerTurn("U10", "anything new?");
  await waitFor(() => modelOf(storeDir("ua-a1")) === "m3", 10_000);
  if (modelOf(storeDir("ua-a1")) !== "m3") F("U10", "Users' agents turned on again, an owner's chat waited out the pause instead of embedding a User store again");
  console.log("U10 ok");
}

// U13: a scan with the install's Auto Recall off leaves no pause that outlasts turning it on.
{
  const installModels = () => `documents ${modelOf(installDir)}, garage ${modelOf(installDir, "garage")}`;
  const atStart = installModels();
  config((c) => { c.memory.embeddingProvider = "ollama:m4"; c.multiUser.enabled = false; c.memory.autoRecall = false; });
  await ownerTurn("U13", "anything new?");
  await sleep(3000);
  if (installModels() !== atStart) F("U13", `control: an install KB was embedded again with the install's Auto Recall off (${atStart}, then ${installModels()})`);
  config((c) => { c.memory.autoRecall = true; });
  await ownerTurn("U13", "anything new?");
  const either = () => modelOf(installDir) === "m4" || modelOf(installDir, "garage") === "m4";
  await waitFor(either, 8_000);
  if (!either()) F("U13", "Auto Recall turned on again, the owner's next chat waited out the pause instead of embedding the install's stale knowledge bases again");
  // Both of the install's KBs embedded again, so U14's scans reach the User stores at once.
  const both = () => modelOf(installDir) === "m4" && modelOf(installDir, "garage") === "m4";
  for (let turn = 0; turn < 4 && !both(); turn += 1) {
    await ownerTurn("U13", "anything new?");
    await waitFor(both, 6_000);
  }
  if (!both()) F("U13", "control: the install's knowledge bases were not both embedded again with m4");
  config((c) => { c.multiUser.enabled = true; });
  console.log("U13 ok");
}

// U14: a User store whose knowledge bases folder can't be listed, between two that can: the scans go on past it, the
// doctor counts it as one that can't be read, and no log or audit line names its agent or its path.
{
  const gatewayLog = join(D, "gateway", "gateway.log");
  const auditLog = join(D, "admin", "audit.jsonl");
  const logStart = readFileSync(gatewayLog, "utf8").length;
  const auditStart = readFileSync(auditLog, "utf8").length;
  const atM4 = () => ["ua-a1", "ua-a4", "ua-b1"].filter((id) => modelOf(storeDir(id)) === "m4").length;
  restoreModes.set(storeDir("ua-a2"), 0o755);
  chmodSync(storeDir("ua-a2"), 0o000);
  try {
    const { check, text } = await doctorCheck("U14");
    if (count(check.title, "can't be read") !== 2 || count(check.title, "with no Documents yet") !== 0) F("U14", `the doctor does not count Beacon's store, whose folder can't be listed, as one that can't be read (with Cinder's: 2): ${check.title}`);
    if (/ua-[a-z0-9]/.test(text) || text.includes(join(D, "agents"))) F("U14", "the doctor's answer names a User agent's id or a path");
    for (let turn = 0; turn < 6 && atM4() < 3; turn += 1) {
      const before = atM4();
      await ownerTurn("U14", "anything new?");
      await waitFor(() => atM4() > before, 6_000);
    }
    if (modelOf(storeDir("ua-a1")) !== "m4") F("U14", "control: Atlas, listed before the store that can't be read, was not embedded again");
    if (modelOf(storeDir("ua-a4")) !== "m4" || modelOf(storeDir("ua-b1")) !== "m4") F("U14", `a store after one that can't be read (Ember and Delta, after Beacon) was not embedded again: Ember ${modelOf(storeDir("ua-a4"))}, Delta ${modelOf(storeDir("ua-b1"))}`);
  } finally {
    chmodSync(storeDir("ua-a2"), 0o755);
  }
  const lines = readFileSync(gatewayLog, "utf8").slice(logStart).split("\n");
  const auditLines = readFileSync(auditLog, "utf8").slice(auditStart).split("\n");
  const leaked = [...lines, ...auditLines].filter((line) => /ua-[a-z0-9]/.test(line) || line.includes(join(D, "agents")));
  if (leaked.length) F("U14", `a gateway log or audit line names a User agent's id or a path: ${leaked[0].slice(0, 200)}`);
  if (!lines.some((line) => /\d+ User agent Documents knowledge base\(s\) couldn't be read/.test(line))) F("U14", "control: no gateway log line counts the store that can't be read");
  console.log("U14 ok");
}

// U15: unit (no gateway): a link swapped in for a User agent's own folder after the stores were listed. Beacon's
// re-embed and its Admin reset read and write nothing of Delta's, whose folder the link names.
{
  await sleep(500);
  const cfg = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
  const seen = [];
  const m9 = { id: "ollama", model: "m9", embedTexts: async (texts) => { seen.push(...texts); return texts.map(() => [1, 0, 0]); } };
  const [beacon] = core.userAgentKnowledgebaseTargets(cfg, { agentId: "ua-a2" }).targets;
  if (!beacon) F("U15", "control: no target for Beacon");
  const deltaRoot = join(D, "agents", "ua-b1");
  const deltaState = join(storeDir("ua-b1"), "documents", "reembed.json");
  // A state for Delta's knowledge base that a re-embed would act on and a reset would clear.
  writeFileSync(deltaState, JSON.stringify({ version: 1, spec: core.memoryEmbeddingSpec(m9), failures: 1, nextAttemptAt: new Date(Date.now() - 60_000).toISOString(), reason: "the embedder failed", updatedAt: new Date().toISOString() }));
  const deltaBefore = JSON.stringify(tree(deltaRoot));
  const beaconRoot = join(D, "agents", "ua-a2");
  renameSync(beaconRoot, `${beaconRoot}.real`);
  symlinkSync(deltaRoot, beaconRoot);
  let result;
  let reset;
  try {
    result = await core.reembedStaleKnowledgebase({ kbDirs: [{ dir: beacon.dir, store: beacon }], embedder: m9 });
    reset = core.resetUserAgentKnowledgebaseReembed(beacon);
  } finally {
    rmSync(beaconRoot);
    renameSync(`${beaconRoot}.real`, beaconRoot);
  }
  if (JSON.stringify(tree(deltaRoot)) !== deltaBefore) F("U15", "a link swapped in for a User agent's folder after the stores were listed let its re-embed or reset change another store's files");
  if (seen.length) F("U15", `a link swapped in for a User agent's folder sent ${seen.some((text) => text.includes("MARK-B1")) ? "another store's" : "some"} text to the embedder`);
  if (result?.reembedded || reset !== "none") F("U15", `a link swapped in for a User agent's folder was not refused: ${JSON.stringify({ result, reset })}`);
  rmSync(deltaState);
  console.log("U15 ok");
}

// U22: a store whose Documents sources folder can't be listed is counted as one that can't be read.
{
  // A model no store's vectors were made with: Ember's store is waiting to be embedded again.
  config((c) => { c.memory.embeddingProvider = "ollama:m8"; });
  const sources = join(storeDir("ua-a4"), "documents", "sources");
  const mode = lstatSync(sources).mode & 0o777;
  const before = (await doctorCheck("U22")).check;
  let after;
  restoreModes.set(sources, mode);
  chmodSync(sources, 0o000);
  try {
    after = (await doctorCheck("U22")).check;
  } finally {
    chmodSync(sources, mode);
  }
  if (count(before.title, "waiting to be embedded again") < 1) F("U22", `control: Ember's store is not waiting to be embedded again with m8: ${before.title}`);
  if (count(after.title, "can't be read") !== count(before.title, "can't be read") + 1) F("U22", `the doctor does not count a store whose sources folder can't be listed as one that can't be read: ${before.title} / ${after.title}`);
  // The same with vectors current for the config's model: m4, which U14 embedded Ember's store with.
  config((c) => { c.memory.embeddingProvider = "ollama:m4"; });
  if (modelOf(storeDir("ua-a4")) !== "m4") F("U22", `control: Ember's vectors are not m4's: ${modelOf(storeDir("ua-a4"))}`);
  const current = (await doctorCheck("U22")).check;
  let unlisted;
  chmodSync(sources, 0o000);
  try {
    unlisted = (await doctorCheck("U22")).check;
  } finally {
    chmodSync(sources, mode);
  }
  if (count(current.title, "current") < 1) F("U22", `control: no store's vectors are current with m4: ${current.title}`);
  if (count(unlisted.title, "can't be read") !== count(current.title, "can't be read") + 1 || count(unlisted.title, "current") !== count(current.title, "current") - 1) F("U22", `the doctor counts a store whose sources folder can't be listed as current when its vectors are current: ${current.title} / ${unlisted.title}`);
  console.log("U22 ok");
}

// P1 to P3: a queued job's checks run when it starts. An owner's chat queues the install's job and each listed User
// store's; with every request answered after 2.5 s, the install's and Atlas's run first and the others wait behind them.
const QUEUED = ["ua-a2", "ua-a4", "ua-b1", "ua-a5"];
const sentWith = (requests, id) => requests.filter((request) => request.input.some((text) => text.includes(STORES[id].mark)));
/** The stores whose job had sent text before `at`: those were running then, not queued. */
const startedBefore = (requests, at) => QUEUED.filter((id) => sentWith(requests, id).some((request) => request.t < at)).map((id) => STORES[id].name);
const queueJobs = async (row, model) => {
  config((c) => { c.memory.embeddingProvider = `ollama:${model}`; });
  await stub("/_test/clear");
  await stub("/_test/set", { delay: 2500 });
  await ownerTurn(row, "anything new?");
  if (!(await waitFor(async () => (await stubState()).requests.length >= 2, 10_000))) F(row, "control: the first two jobs never reached the embedder");
};

// P1: the embedder changes while jobs are queued, and no chat follows.
{
  await queueJobs("P1", "m9");
  config((c) => { c.memory.embeddingProvider = "ollama:m10"; });
  const changedAt = Date.now();
  if (!(await stubQuiet(4000, 120_000))) F("P1", "control: the stub embedder never went quiet after the jobs");
  const { requests } = await stubState();
  await stub("/_test/set", { delay: 0 });
  const early = startedBefore(requests, changedAt);
  if (early.length) F("P1", `control: a job that should have been queued had started before the change: ${early.join(", ")}`);
  const unsent = QUEUED.filter((id) => sentWith(requests, id).length === 0).map((id) => STORES[id].name);
  if (unsent.length) F("P1", `control: a queued job sent nothing to the embedder: ${unsent.join(", ")}`);
  const old = QUEUED.filter((id) => sentWith(requests, id).some((request) => request.model !== "m10")).map((id) => STORES[id].name);
  if (old.length) F("P1", `a job queued before the embedder changed and started after it sent its store's text with the old model: ${old.join(", ")}`);
  const stale = QUEUED.filter((id) => modelOf(storeDir(id)) !== "m10").map((id) => `${STORES[id].name} ${modelOf(storeDir(id))}`);
  if (stale.length) F("P1", `a job queued before the embedder changed and started after it did not leave the new model's vectors: ${stale.join(", ")}`);
  console.log("P1 ok");
}

// P2: Users' agents are turned off while their stores' jobs are queued, and no chat follows.
{
  await queueJobs("P2", "m11");
  config((c) => { c.multiUser.enabled = false; });
  const offAt = Date.now();
  const before = snapshot();
  try {
    if (!(await stubQuiet(4000, 120_000))) F("P2", "control: the stub embedder never went quiet after the jobs");
    const { requests } = await stubState();
    await stub("/_test/set", { delay: 0 });
    const early = startedBefore(requests, offAt);
    if (early.length) F("P2", `control: a job that should have been queued had started before the switch went off: ${early.join(", ")}`);
    const sent = QUEUED.filter((id) => sentWith(requests, id).length > 0).map((id) => STORES[id].name);
    if (sent.length) F("P2", `with Users' agents turned off while their jobs were queued, a queued job sent a store's text to the embedder: ${sent.join(", ")}`);
    const written = changedSince(before).filter((id) => id !== "ua-a1" && id !== "the install").map((id) => STORES[id].name);
    if (written.length) F("P2", `with Users' agents turned off while their jobs were queued, a queued job wrote a store: ${written.join(", ")}`);
  } finally {
    config((c) => { c.multiUser.enabled = true; });
  }
  console.log("P2 ok");
}

// P3: the queued store jobs start with Users' agents off (an owner's chat follows the switch, so a tree whose jobs read
// the latest chat's config sees it off too); turned on again, the first owner's chat embeds those stores again.
{
  await queueJobs("P3", "m12");
  config((c) => { c.multiUser.enabled = false; });
  await ownerTurn("P3", "anything new?");
  if (!(await stubQuiet(4000, 120_000))) F("P3", "control: the stub embedder never went quiet after the jobs");
  await stub("/_test/set", { delay: 0 });
  const whileOff = QUEUED.filter((id) => modelOf(storeDir(id)) === "m12").map((id) => STORES[id].name);
  if (whileOff.length) F("P3", `control: a queued store job embedded its store with Users' agents off: ${whileOff.join(", ")}`);
  config((c) => { c.multiUser.enabled = true; });
  await ownerTurn("P3", "anything new?");
  await waitFor(() => QUEUED.every((id) => modelOf(storeDir(id)) === "m12"), 30_000);
  const paused = QUEUED.filter((id) => modelOf(storeDir(id)) !== "m12").map((id) => STORES[id].name);
  if (paused.length) F("P3", `Users' agents turned on again, the first owner's chat waited out a pause instead of embedding these stores again: ${paused.join(", ")}`);
  console.log("P3 ok");
}

// U23: two jobs that fail (the admin audit can't be written when they end) free their slots: an owner's chat after
// them still embeds two other stores again.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m13"; });
  await stub("/_test/clear");
  await stub("/_test/set", { delay: 1500 });
  const gatewayLog = join(D, "gateway", "gateway.log");
  const auditLog = join(D, "admin", "audit.jsonl");
  const logStart = readFileSync(gatewayLog, "utf8").length;
  const failed = () => readFileSync(gatewayLog, "utf8").slice(logStart).split("\n").filter((line) => line.includes("knowledge base re-embed failed")).length;
  const mode = lstatSync(auditLog).mode & 0o777;
  await userTurn("U23", "ua-b1", "anything new?");
  await userTurn("U23", "ua-a1", "anything new?");
  const reached = async () => {
    const texts = await sentTexts();
    return ["MARK-B1", "MARK-A1"].every((mark) => texts.some((text) => text.includes(mark)));
  };
  if (!(await waitFor(reached, 10_000))) F("U23", "control: Delta's and Atlas's own jobs never reached the embedder");
  chmodSync(auditLog, 0o444);
  try {
    await waitFor(() => failed() >= 2, 15_000);
  } finally {
    chmodSync(auditLog, mode);
  }
  await stub("/_test/set", { delay: 0 });
  if (failed() < 2) F("U23", `control: the two jobs did not fail (${failed()} failure lines)`);
  if (modelOf(storeDir("ua-b1")) !== "m13" || modelOf(storeDir("ua-a1")) !== "m13") F("U23", "control: the failed jobs had not written their stores' vectors");
  await ownerTurn("U23", "anything new?");
  const others = ["ua-a2", "ua-a4"];
  await waitFor(() => others.every((id) => modelOf(storeDir(id)) === "m13"), 20_000);
  const waiting = others.filter((id) => modelOf(storeDir(id)) !== "m13").map((id) => STORES[id].name);
  if (waiting.length) F("U23", `after two jobs failed, an owner's chat did not embed other stores again (a failed job's slot was not freed): ${waiting.join(", ")}`);
  console.log("U23 ok");
}

// J1 to J4: a running job reads the config again before each batch (one entry a request) and stops when the embedder's
// destination changes, Users' agents are turned off, or its store is no longer listed. Flint's own job (eight entries,
// each answered after 1.5 s) is changed under once its first entry is in; the entry in flight finishes, no later one is
// sent, nothing is written or recorded, and Flint's next chat embeds it.
const PI_AGENT = process.env.PI_CODING_AGENT_DIR ?? join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "pi-agent");
const flintSent = async () => (await stubState()).requests.filter((request) => request.input.some((text) => text.includes("MARK-A5")));
const auditText = () => readFileSync(join(D, "admin", "audit.jsonl"), "utf8");
const flintState = join(storeDir("ua-a5"), "documents", "reembed.json");
const editJson = (path, edit) => {
  const value = existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
  edit(value);
  writeFileSync(path, JSON.stringify(value, null, 2) + "\n");
};
/**
 * Flint's own chat starts its job; once its first entry is in, `change` runs. `old` tells a request to the destination
 * from before the change. Fails `row` when a later entry reached it, or the job wrote, recorded or audited anything.
 */
const stopsMidJob = async (row, what, change, old) => {
  await stub("/_test/clear");
  await stub("/_test/set", { slow: { text: "MARK-A5", ms: 1500 } });
  const before = JSON.stringify(tree(storeDir("ua-a5")));
  const auditStart = auditText().length;
  await userTurn(row, "ua-a5", "anything new?");
  if (!(await waitFor(async () => (await flintSent()).length > 0, 10_000))) F(row, "control: Flint's own job never reached the embedder");
  change();
  const changedAt = Date.now();
  const quiet = await stubQuiet(3000, 30_000);
  await stub("/_test/set", { slow: null });
  if (!quiet) F(row, "control: the stub embedder never went quiet after the change");
  const sent = await flintSent();
  const beforeChange = sent.filter((request) => request.t < changedAt).length;
  if (beforeChange !== 1) F(row, `control: ${beforeChange} of Flint's entries had been sent before the change, not one`);
  const toOld = sent.filter(old).length;
  if (toOld !== 1) F(row, `${what}, a job went on sending after its first batch: ${toOld} of Flint's 8 entries`);
  if (JSON.stringify(tree(storeDir("ua-a5"))) !== before) F(row, `${what}, a job wrote Flint's store after its first batch`);
  if (existsSync(flintState)) F(row, `${what}, a stopped job left a re-embed state: ${readFileSync(flintState, "utf8").slice(0, 200)}`);
  const audited = auditText().slice(auditStart).split("\n").filter((line) => line.includes("\"kb_reembedded\""));
  if (audited.length) F(row, `${what}, a stopped job wrote an audit line: ${audited[0].slice(0, 200)}`);
};
/** Flint's next chat: all 8 entries go where `fresh` says, and its vectors are the model's. */
const nextChatEmbeds = async (row, what, fresh, model) => {
  await stub("/_test/clear");
  await userTurn(row, "ua-a5", "anything new?");
  await waitFor(() => modelOf(storeDir("ua-a5")) === model, 20_000);
  const sent = (await flintSent()).filter(fresh).length;
  if (modelOf(storeDir("ua-a5")) !== model || sent < 8) F(row, `the next chat after a stopped job ${what} did not embed Flint again: ${sent} of its 8 entries sent, its vectors ${modelOf(storeDir("ua-a5"))}`);
};

// J1: the embedder's model changes after a job's first batch: Flint's own job, then the install's.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m14"; });
  await stopsMidJob("J1", "with the embedder changed", () => config((c) => { c.memory.embeddingProvider = "ollama:m15"; }), (request) => request.model === "m14");
  await nextChatEmbeds("J1", "(the model changed)", (request) => request.model === "m15", "m15");
  // The install's job, alone (Users' agents off): its Documents KB holds two entries. Its garage KB (one entry) may come
  // first; that job ends, and the next owner's chat takes Documents.
  config((c) => { c.multiUser.enabled = false; });
  try {
    const docs = /MARK-INSTALL-(DOCS|SLOW)/;
    const installSent = async () => (await stubState()).requests.filter((request) => request.input.some((text) => /MARK-INSTALL/.test(text)));
    await stub("/_test/set", { slow: { text: "MARK-INSTALL", ms: 1500 } });
    const before = JSON.stringify(tree(join(installDir, "documents")));
    let changedAt;
    for (let turn = 0; turn < 3 && changedAt === undefined; turn += 1) {
      await stub("/_test/clear");
      await ownerTurn("J1", "anything new?");
      if (!(await waitFor(async () => (await installSent()).length > 0, 10_000))) break;
      const [first] = await installSent();
      if (first.input.some((text) => docs.test(text))) {
        config((c) => { c.memory.embeddingProvider = "ollama:m16"; });
        changedAt = Date.now();
      } else {
        await waitFor(() => modelOf(installDir, "garage") === "m15", 10_000);
        await sleep(500);
      }
    }
    if (changedAt === undefined) F("J1", "control: the install's job never started on its Documents knowledge base");
    const quiet = await stubQuiet(3000, 30_000);
    await stub("/_test/set", { slow: null });
    if (!quiet) F("J1", "control: the stub embedder never went quiet after the change");
    const sent = (await installSent()).filter((request) => request.input.some((text) => docs.test(text)));
    if (sent.filter((request) => request.t < changedAt).length !== 1) F("J1", "control: the install's Documents job had not sent exactly one entry before the change");
    const toOld = sent.filter((request) => request.model === "m15").length;
    if (toOld !== 1) F("J1", `with the embedder changed, the install's job went on sending after its first batch: ${toOld} of its Documents' 2 entries`);
    if (JSON.stringify(tree(join(installDir, "documents"))) !== before) F("J1", "with the embedder changed, the install's job wrote its Documents knowledge base after its first batch");
    await stub("/_test/clear");
    for (let turn = 0; turn < 3 && modelOf(installDir) !== "m16"; turn += 1) {
      await ownerTurn("J1", "anything new?");
      await waitFor(() => modelOf(installDir) === "m16", 8_000);
    }
    const fresh = (await installSent()).filter((request) => request.model === "m16" && request.input.some((text) => docs.test(text))).length;
    if (modelOf(installDir) !== "m16" || fresh < 2) F("J1", `the next owner's chats after the install's stopped job did not embed its Documents again: ${fresh} of 2 entries sent, its vectors ${modelOf(installDir)}`);
  } finally {
    config((c) => { c.multiUser.enabled = true; });
  }
  console.log("J1 ok");
}

// J2: the same model moved to another address, then to another key: a registered enterprise endpoint (its address and
// key read from the isolated models.json and auth.json on each use), the stub under two names (127.0.0.1, localhost).
{
  const port = new URL(STUB).port;
  editJson(join(PI_AGENT, "models.json"), (m) => { m.providers = { ...(m.providers ?? {}), "enterprise-openai": { baseUrl: `http://127.0.0.1:${port}/v1` } }; });
  editJson(join(PI_AGENT, "auth.json"), (a) => { a["enterprise-openai"] = { type: "api_key", key: "synthetic-kb-endpoint-key-a" }; });
  config((c) => { c.memory.embeddingProvider = "enterprise-openai:m17"; });
  const moveTo = (host) => editJson(join(PI_AGENT, "models.json"), (m) => { m.providers["enterprise-openai"].baseUrl = `http://${host}:${port}/v1`; });
  await stopsMidJob("J2", "with the endpoint's address moved", () => moveTo("localhost"), (request) => request.host === `127.0.0.1:${port}`);
  await nextChatEmbeds("J2", "(the address moved)", (request) => request.host === `localhost:${port}`, "m17");
  // Another key, at the same address, with a model Flint's vectors weren't made with.
  config((c) => { c.memory.embeddingProvider = "enterprise-openai:m18"; });
  const setKey = (key) => editJson(join(PI_AGENT, "auth.json"), (a) => { a["enterprise-openai"].key = key; });
  await stopsMidJob("J2", "with the endpoint's key changed", () => setKey("synthetic-kb-endpoint-key-b"), (request) => request.key === "Bearer synthetic-kb-endpoint-key-a");
  await nextChatEmbeds("J2", "(the key changed)", (request) => request.key === "Bearer synthetic-kb-endpoint-key-b", "m18");
  console.log("J2 ok");
}

// J3: Users' agents turned off mid-job; on again, the next chat embeds the store (the stopped job left no pause).
{
  config((c) => { c.memory.embeddingProvider = "ollama:m19"; });
  try {
    await stopsMidJob("J3", "with Users' agents turned off", () => config((c) => { c.multiUser.enabled = false; }), (request) => request.model === "m19");
  } finally {
    config((c) => { c.multiUser.enabled = true; });
  }
  await nextChatEmbeds("J3", "(Users' agents off, then on)", (request) => request.model === "m19", "m19");
  console.log("J3 ok");
}

// J4: the store no longer listed mid-job, its agent still listed: knowledge base recall turned off (a User store's
// Documents is then not one of the targets). A removal is U4's: the job's removal check stops it.
{
  config((c) => { c.memory.embeddingProvider = "ollama:m20"; });
  const recall = (enabled) => config((c) => {
    c.knowledgebases = { ...(c.knowledgebases ?? {}), recall: { ...(c.knowledgebases?.recall ?? {}) } };
    if (enabled) delete c.knowledgebases.recall.enabled;
    else c.knowledgebases.recall.enabled = false;
  });
  try {
    await stopsMidJob("J4", "with its store no longer listed", () => recall(false), (request) => request.model === "m20");
  } finally {
    recall(true);
  }
  if (!core.userAgentKnowledgebaseTargets(JSON.parse(readFileSync(process.env.CONFIG, "utf8")), { agentId: "ua-a5" }).targets.length) F("J4", "control: Flint's store is not listed with knowledge base recall on again");
  await nextChatEmbeds("J4", "(its store not listed, then listed)", (request) => request.model === "m20", "m20");
  console.log("J4 ok");
}

// J5, J6: the install's job, alone (Users' agents off), on its two-entry Documents KB after a change to `model`; `off`
// runs once its first entry is in, and `on` puts it back. Its garage KB (one entry) may come first; that job ends, and
// the next owner's chat takes Documents. No later entry is sent, Documents is unchanged, no audit line for it; then the
// next owner's chats embed Documents with `model` (the stopped job left no pause).
const installStopsMidJob = async (row, what, model, off, on) => {
  const docs = /MARK-INSTALL-(DOCS|SLOW)/;
  const installSent = async () => (await stubState()).requests.filter((request) => request.input.some((text) => /MARK-INSTALL/.test(text)));
  const docsSent = async () => (await installSent()).filter((request) => request.input.some((text) => docs.test(text)));
  config((c) => { c.memory.embeddingProvider = `ollama:${model}`; c.multiUser.enabled = false; });
  try {
    await stub("/_test/set", { slow: { text: "MARK-INSTALL", ms: 1500 } });
    const before = JSON.stringify(tree(join(installDir, "documents")));
    let changedAt;
    let auditStart;
    try {
      for (let turn = 0; turn < 3 && changedAt === undefined; turn += 1) {
        await stub("/_test/clear");
        await ownerTurn(row, "anything new?");
        if (!(await waitFor(async () => (await installSent()).length > 0, 10_000))) break;
        const [first] = await installSent();
        if (first.input.some((text) => docs.test(text))) {
          auditStart = auditText().length;
          off();
          changedAt = Date.now();
        } else {
          await waitFor(() => modelOf(installDir, "garage") === model, 10_000);
          await sleep(500);
        }
      }
      if (changedAt === undefined) F(row, "control: the install's job never started on its Documents knowledge base");
      const quiet = await stubQuiet(3000, 30_000);
      await stub("/_test/set", { slow: null });
      if (!quiet) F(row, "control: the stub embedder never went quiet after the change");
      const sent = await docsSent();
      if (sent.filter((request) => request.t < changedAt).length !== 1) F(row, "control: the install's Documents job had not sent exactly one entry before the change");
      if (sent.length !== 1) F(row, `${what}, the install's job went on sending after its first batch: ${sent.length} of its Documents' 2 entries`);
      if (JSON.stringify(tree(join(installDir, "documents"))) !== before) F(row, `${what}, the install's job wrote its Documents knowledge base after its first batch`);
      const audited = auditText().slice(auditStart ?? 0).split("\n").filter((line) => line.includes("\"kb_reembedded\"") && line.includes("\"knowledgebase\":\"documents\""));
      if (audited.length) F(row, `${what}, the install's stopped job wrote an audit line: ${audited[0].slice(0, 200)}`);
    } finally {
      on();
    }
    await stub("/_test/clear");
    for (let turn = 0; turn < 3 && modelOf(installDir) !== model; turn += 1) {
      await ownerTurn(row, "anything new?");
      await waitFor(() => modelOf(installDir) === model, 8_000);
    }
    const fresh = (await docsSent()).filter((request) => request.model === model).length;
    if (modelOf(installDir) !== model || fresh < 2) F(row, `the next owner's chats after the install's stopped job (${what.replace(/^with /, "")}, then on) did not embed its Documents again: ${fresh} of 2 entries sent, its vectors ${modelOf(installDir)}`);
  } finally {
    config((c) => { c.multiUser.enabled = true; });
  }
};

// J5: the install's Auto Recall turned off mid-job.
{
  await installStopsMidJob("J5", "with the install's Auto Recall turned off", "m21",
    () => config((c) => { c.memory.autoRecall = false; }),
    () => config((c) => { c.memory.autoRecall = true; }));
  console.log("J5 ok");
}

// J6: knowledge base recall turned off mid-job.
{
  const recall = (enabled) => config((c) => {
    c.knowledgebases = { ...(c.knowledgebases ?? {}), recall: { ...(c.knowledgebases?.recall ?? {}) } };
    if (enabled) delete c.knowledgebases.recall.enabled;
    else c.knowledgebases.recall.enabled = false;
  });
  await installStopsMidJob("J6", "with knowledge base recall turned off", "m22", () => recall(false), () => recall(true));
  console.log("J6 ok");
}

// U11: counts only, everywhere the Admin reads.
{
  const leaks = [];
  for (const answer of answers) if (/ua-[a-z0-9]/.test(answer)) leaks.push(`an Admin answer: ${answer.slice(0, 120)}`);
  const log = readFileSync(join(D, "gateway", "gateway.log"), "utf8").split("\n").filter((line) => /knowledge base/i.test(line));
  for (const line of log) if (/ua-[a-z0-9]/.test(line)) leaks.push(`a gateway log line: ${line.slice(0, 160)}`);
  const audit = readFileSync(join(D, "admin", "audit.jsonl"), "utf8").split("\n").filter((line) => line.includes("\"kb_"));
  if (!audit.some((line) => line.includes("\"scope\":\"user_agent\""))) leaks.push("control: no audit line for a User store's re-embed");
  if (!log.some((line) => line.includes("a User agent's Documents knowledge base embedded again"))) leaks.push("control: no gateway log line for a User store's re-embed");
  if (!log.some((line) => line.includes("a User agent's Documents knowledge base not embedded again"))) leaks.push("control: no gateway log line for a User store's failed re-embed");
  if (!audit.some((line) => line.includes("\"scope\":\"user_agent\"") && line.includes("\"vectors\":\"missing\""))) leaks.push("control: no audit line for a User store's failed re-embed");
  for (const line of audit) if (/ua-[a-z0-9]/.test(line)) leaks.push(`an audit line: ${line.slice(0, 160)}`);
  if (leaks.length) F("U11", `a User agent's id where the Admin reads it: ${leaks.join("; ")}`);
  console.log("U11 ok");
}

// U12: the doctor's cap.
{
  const index = JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
  const listedBefore = index.agents.filter((agent) => agent.removed !== true).length;
  for (let n = 0; n < 200; n += 1) index.agents.push({ ...index.agents[0], id: `ua-z${n}`, name: `Extra ${n}` });
  writeFileSync(join(D, "agents", "index.json"), JSON.stringify(index));
  const { check, text } = await doctorCheck("U12");
  if (count(check.title, "more not checked") !== listedBefore || !check.title.includes("at most 200 a run")) F("U12", `the doctor does not say how many User stores it didn't check (${listedBefore} of ${listedBefore + 200}): ${check.title}`);
  if (/ua-[a-z0-9]/.test(text)) F("U12", "the doctor's answer names a User agent's id");
  console.log("U12 ok");
}

if (failures.length) {
  console.error(`${failures.length} failure(s):\n${failures.join("\n")}`);
  process.exit(1);
}
