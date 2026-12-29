// The test half of scripts/smoke-teams-approval-cards.sh (#786): run by it, with the gateway, the Teams stub and the
// model stub up (no gateway for `cp-compare` and `leak`). One phase per run: `main` (C1 to C10, C13), `cp-console`,
// `cp-teams` and `cp-compare` (CP), `restricted` (C3s, C2h), `short` (C9, C11), `leak` (C12). What a later phase needs
// is kept in UNIT_DIR/state.json. Exits 1 at the first failed row, naming it.
import { randomBytes, randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, rmdirSync, statSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";

const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const gw = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);

const PHASE = process.argv[2];
const { BASE, TEAMS_STUB_URL: STUB, DATA, LOG_DIR, UNIT_DIR } = process.env;
const RUNTIME = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const TENANT = process.env.TEAMS_SMOKE_TENANT_ID;
const BOT_ID = `28:${process.env.TEAMS_SMOKE_APP_ID}`;
const SERVICE_URL = `${STUB}/teams/`;
const { privateKey } = JSON.parse(process.env.TC_IDENTITY_KEYS);
const AAD = {
  A: "0a0a0a0a-0000-4000-8000-00000000000a", // linked to user-a, an Admin; in ownerSenders
  B: "0b0b0b0b-0000-4000-8000-00000000000b", // linked to user-b, an Admin; in ownerSenders
  O: "0c0c0c0c-0000-4000-8000-00000000000c", // an owner with no link
  L: "0d0d0d0d-0000-4000-8000-00000000000d", // linked to user-l, a User with no agent of their own; in ownerSenders
  E: "0e0e0e0e-0000-4000-8000-00000000000e", // linked to user-e, an Admin; allowed, but not in ownerSenders
  G: "0f0f0f0f-0000-4000-8000-00000000000f", // links to user-x with a code issued before user-x's demotion (L14)
  H: "01010101-0000-4000-8000-000000000001", // links to user-y with a code from a late, older-signed request (L16)
  I: "02020202-0000-4000-8000-000000000002", // links to user-w with a code whose demotion couldn't be written (L18)
  J: "03030303-0000-4000-8000-000000000003", // links to user-v with a late request's code, after a restart (L19)
  K: "04040404-0000-4000-8000-000000000004", // links to user-u: L18 with the demotion in the code's own second (L18b)
  M: "05050505-0000-4000-8000-000000000005", // links to user-t: L14 redeemed after a restart (L14b)
};
const CHANNEL = "19:cards-owner-channel@thread.tacv2"; // in ownerChannels
const GROUP = "19:cards-group@thread.v2";
const STATE_FILE = join(UNIT_DIR, "state.json");
const state = existsSync(STATE_FILE) ? JSON.parse(readFileSync(STATE_FILE, "utf8")) : { cardIds: [], forged: [] };
const saveState = () => writeFileSync(STATE_FILE, JSON.stringify(state, null, 2));

const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  process.exit(1);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
/** JSON with object keys sorted: a comparison that doesn't depend on the order fields were written in. */
const canonical = (value) => JSON.stringify(value, (_key, item) => (item && typeof item === "object" && !Array.isArray(item) ? Object.fromEntries(Object.entries(item).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))) : item));
const same = (row, got, want, what) => {
  if (canonical(got) !== canonical(want)) F(row, `${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};

const T = gw;
const TEXT = {
  LINKED: T.TEAMS_LINKED_TEXT,
  HINT: T.TEAMS_CARD_LINK_HINT_TEXT,
  NOT_YOURS: T.TEAMS_CARD_NOT_YOURS_TEXT,
  UNKNOWN: T.TEAMS_CARD_UNKNOWN_TEXT,
  EXPIRED: T.TEAMS_CARD_EXPIRED_TEXT,
  ADMIN_ONLY: T.TEAMS_CARD_ADMIN_ONLY_TEXT,
  ADVANCED: T.TEAMS_CARD_ADVANCED_TEXT,
  STILL: T.TEAMS_CARD_STILL_DECIDING_TEXT,
};
for (const [name, value] of Object.entries(TEXT)) if (typeof value !== "string" || !value) F("setup", `${name} isn't exported`);
if (typeof T.teamsCardMoreText !== "function") F("setup", "teamsCardMoreText isn't exported");
// Not exported (a constant of the connector): the text a redelivered button press is answered with.
const REDELIVERED = "This button press was already received.";
const CARD_TYPE = "application/vnd.microsoft.card.adaptive";

// --- The Console's side: signed requests ---
/** `ts`: the signature's time in seconds (default now), for a row that sends one signed earlier. */
const sign = (method, target, bodyText, headers, ts) => {
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, scope: "request", method, target, body: bodyText ?? null, ...(ts !== undefined ? { ts } : {}) }) };
};
const as = (user, role = "user") => ({ "x-mindstone-admin-token": process.env.TC_ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
async function call(method, path, headers, body, { ts } = {}) {
  const text = body === undefined ? undefined : JSON.stringify(body);
  const base = { authorization: `Bearer ${process.env.TC_GATEWAY_TOKEN}`, "content-type": "application/json", ...headers };
  const res = await fetch(BASE + path, { method, headers: sign(method, path, text, base, ts), ...(text === undefined ? {} : { body: text }) });
  const out = await res.text();
  let json;
  try {
    json = JSON.parse(out);
  } catch {}
  return { status: res.status, text: out, json };
}
const consoleDecide = (id, decision) => call("POST", `/admin/approvals/${id}/${decision}`, as("user-a", "admin"), {});

// --- The Console's signed Admin list (#786 S1): POST /admin/teams/admins, as the Console sends it ---
const LIST_PATH = "/admin/teams/admins";
const LIST_PURPOSE = "mindstone.teams.admins.v1";
// user-l is on the list on purpose: their link says user, so the link's role alone must keep them from a card.
// user-x likewise (L14): their link's role, from a code issued before a demotion, must be what keeps them from a card.
const LIST_ADMINS = ["user-a", "user-b", "user-e", "user-l", "user-x", "user-y", "user-w", "user-v", "user-u"];
/**
 * One push, signed with the smoke's Console key exactly as the Console signs (request scope: the method, this target,
 * the body's hash and a nonce, at the real time). `sequence` defaults to the next one; `user`, `scope`, `issuedAt` and
 * `purpose` let a row send what the Console never would.
 */
async function pushList({ admins = LIST_ADMINS, sequence, issuedAt = new Date().toISOString(), purpose = LIST_PURPOSE, user = "mindstone-console", role = "admin", scope = "request" } = {}) {
  const seq = sequence ?? (state.seq ?? 0) + 1;
  const text = JSON.stringify({ purpose, sequence: seq, issuedAt, admins });
  const headers = { authorization: `Bearer ${process.env.TC_GATEWAY_TOKEN}`, "content-type": "application/json", "x-mindstone-admin-token": process.env.TC_ADMIN_TOKEN, "x-mindstone-user-id": user, "x-mindstone-user-role": role };
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name)));
  const signature = scope === "request"
    ? signedHeaders({ privateKey, headers: identity, scope, method: "POST", target: LIST_PATH, body: text })
    : signedHeaders({ privateKey, headers: identity, scope, model: "mindstone/default" });
  const res = await fetch(BASE + LIST_PATH, { method: "POST", headers: { ...headers, ...signature }, body: text });
  const out = await res.text();
  let json;
  try {
    json = JSON.parse(out);
  } catch {}
  if (res.status === 200) {
    state.seq = seq;
    state.listAt = Date.now();
    saveState();
  }
  return { status: res.status, json, text: out, sequence: seq };
}
/** Off for the rows that need no list, or a stale one; on, a card row first pushes a list when the last is a minute old. */
let autoList = PHASE !== "list";
async function ensureList(row) {
  if (!autoList || Date.now() - (state.listAt ?? 0) < 60_000) return;
  const pushed = await pushList();
  if (pushed.status !== 200) F(row, `the Console's Admin list wasn't taken: ${pushed.status} ${pushed.text}`);
}
const linkRole = (aad) => JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8")).links[aad]?.role;
const adminsFile = () => join(DATA, "connectors", "teams", "admins.json");
const adminsText = () => (existsSync(adminsFile()) ? readFileSync(adminsFile(), "utf8") : "");

// --- The Teams side ---
const sentList = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
const editList = async () => (await (await fetch(`${STUB}/_test/edits`)).json()).edits;
async function post(act, jwt = {}) {
  const res = await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${BASE}/api/messages`, activity: act, jwt }) });
  return res.json();
}
const chatTypes = { personal: "personal", group: "groupChat", channel: "channel" };
function activity(conv, type, aad, extra = {}) {
  return {
    type: "message",
    id: `act-${randomUUID()}`,
    timestamp: new Date().toISOString(),
    serviceUrl: SERVICE_URL,
    channelId: "msteams",
    from: { id: `29:${aad.slice(0, 8)}`, name: "Smoke sender", aadObjectId: aad },
    recipient: { id: BOT_ID, name: "MindStone" },
    conversation: { id: conv, conversationType: chatTypes[type], tenantId: TENANT },
    channelData: { tenant: { id: TENANT } },
    ...extra,
  };
}
const dmOf = (aad) => `a:dm-${aad.slice(0, 8)}`;
const mention = { entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT_ID, name: "MindStone" } }] };
/** Sends a message and returns the replies that came back (full stub records). */
async function say(row, conv, type, aad, text, { reply = true } = {}) {
  await ensureList(row);
  const before = (await sentList()).length;
  const act = activity(conv, type, aad, { text: type === "personal" ? text : `<at>MindStone</at> ${text}`, ...(type === "personal" ? {} : mention) });
  const { status } = await post(act);
  if (status !== 200) F(row, `the gateway answered a message ${status}`);
  const until = Date.now() + (reply ? 30_000 : 2_500);
  while (Date.now() < until) {
    if (reply && (await sentList()).length > before) {
      await sleep(800); // a card follows its reply at once; another reply would be a defect: give either the chance to show
      break;
    }
    await sleep(100);
  }
  return (await sentList()).slice(before);
}
const dm = (row, aad, text, options) => say(row, dmOf(aad), "personal", aad, text, options);

/** A press of a card's button: Action.Execute (an invoke) or Action.Submit (a message with the data as its value). */
function pressActivity({ conv, type = "personal", aad, cardId, choice, form = "execute", data, id }) {
  const value = data ?? { c: cardId, d: choice };
  const base = activity(conv, type, aad, id ? { id } : {});
  if (form === "submit") return { ...base, value };
  return { ...base, type: "invoke", name: "adaptiveCard/action", value: { action: { type: "Action.Execute", verb: "mindstone.approval", data: value } } };
}
/** Presses and returns {status, body, text}: text is the answer card's text for an invoke. */
async function press(row, options, jwt = {}) {
  await ensureList(row);
  const act = options.activity ?? pressActivity(options);
  const answer = await post(act, jwt);
  const text = answer.body?.value?.body?.[0]?.text;
  return { ...answer, text, activity: act };
}
/** An answer the person can act on again (keepCard): a message beside the card, which stays as it was. */
function messageAnswer(row, res, text, what) {
  same(row, [res.status, res.body], [200, { statusCode: 200, type: "application/vnd.microsoft.activity.message", value: text }], `${what}: the invoke's answer (a message, the card kept)`);
}
/** An invoke's answer: 200 and an Adaptive Card holding exactly `text`, never a card id. */
function answeredWith(row, res, text, what) {
  same(row, res.status, 200, `${what}: the status`);
  same(row, [res.body?.statusCode, res.body?.type, res.body?.value?.type, res.body?.value?.version], [200, CARD_TYPE, "AdaptiveCard", "1.5"], `${what}: the invoke answer's shape`);
  same(row, res.body?.value?.body, [{ type: "TextBlock", text, wrap: true }], `${what}: the answer card`);
  for (const id of [...state.cardIds, ...state.forged]) if (JSON.stringify(res.body).includes(id)) F(row, `${what}: the answer holds a card id`);
}

// --- What the gateway stored ---
const approvalsFile = join(DATA, "approvals", "actions.json");
const actions = () => (existsSync(approvalsFile) ? JSON.parse(readFileSync(approvalsFile, "utf8")).actions : []);
const approval = (id) => actions().find((action) => action.id === id);
const auditFile = join(DATA, "admin", "audit.jsonl");
const audits = () => (existsSync(auditFile) ? readFileSync(auditFile, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
const allowList = () => JSON.parse(readFileSync(process.env.CONFIG, "utf8")).sandbox?.egress?.allow ?? [];
const proxyAllow = () => (existsSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE) ? JSON.parse(readFileSync(process.env.MINDSTONE_EGRESS_ALLOW_FILE, "utf8")).allow : null);
const cardsPath = join(DATA, "connectors", "teams", "cards.json");
const cards = () => (existsSync(cardsPath) ? JSON.parse(readFileSync(cardsPath, "utf8")).cards : {});
const permsFile = join(DATA, "admin", "permissions.json");
const setAdvanced = (on) => {
  mkdirSync(join(DATA, "admin"), { recursive: true });
  const now = Date.now();
  writeFileSync(permsFile, JSON.stringify(on ? { advancedSettings: true, grantedBy: "user-a", grantedAt: new Date(now - 60_000).toISOString(), expiresAt: new Date(now + 3_600_000).toISOString() } : { advancedSettings: false }));
};
function filesUnder(dir, skip = () => false) {
  const out = [];
  if (!existsSync(dir)) return out;
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    if (skip(full)) continue;
    const stat = statSync(full);
    if (stat.isDirectory()) out.push(...filesUnder(full, skip));
    else if (stat.isFile()) out.push(full);
  }
  return out;
}
/** Every transcript line under the runtime, as {file, line, entry}. */
const transcriptLines = () =>
  filesUnder(DATA)
    .filter((file) => file.endsWith(".jsonl") && file.includes("/transcripts/"))
    .flatMap((file) => readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => ({ file, line, entry: JSON.parse(line) })));
const decidedEvents = (approvalId) => transcriptLines().filter(({ entry }) => entry.metadata?.event === "approval_decided" && (!approvalId || entry.metadata.approvalId === approvalId));

/** What a press may never change when it is refused. */
const snapshot = async () => ({
  actions: existsSync(approvalsFile) ? readFileSync(approvalsFile, "utf8") : "",
  audit: audits().length,
  allow: allowList(),
  proxy: proxyAllow(),
  decided: decidedEvents().length,
  edits: (await editList()).length,
  sent: (await sentList()).length,
});
/**
 * Nothing a refused press may change changed. `refusal` ({reason, conversation, sender}): the one audit line every card
 * refusal writes (why, where, who), with no card id in it; without it, no audit line at all.
 */
async function unchanged(row, before, what, { replies = 0, refusal } = {}) {
  await sleep(400);
  const after = await snapshot();
  if (refusal) {
    const added = audits().slice(before.audit);
    same(row, added.map(({ at: _at, ts: _ts, ...line }) => line), [{ action: "refused", reason: refusal.reason, via: "teams", conversation: refusal.conversation, ...(refusal.sender ? { sender: refusal.sender } : {}) }], `${what}: the refusal's audit line`);
    for (const id of [...state.cardIds, ...state.forged]) if (JSON.stringify(added).includes(id)) F(row, `${what}: a card id in the refusal's audit line`);
    after.audit -= 1;
  }
  const got = { ...after, sent: after.sent - before.sent };
  const want = { ...before, sent: replies };
  const changed = Object.keys(want).filter((key) => canonical(got[key]) !== canonical(want[key]));
  if (changed.length) F(row, `${what}: a refused press changed ${changed.map((key) => (key === "actions" ? "approvals/actions.json" : `${key} (${JSON.stringify(want[key])} -> ${JSON.stringify(got[key])})`)).join(", ")}`);
}

// --- The Teams link of each smoke person, made as a person makes it ---
async function link(row, aad, user, role) {
  const issued = await call("POST", "/user/teams/link-code", as(user, role));
  if (issued.status !== 200 || !issued.json?.code) F(row, `a link code for ${user}: ${issued.status} ${issued.text}`);
  const replies = await dm(row, aad, issued.json.code);
  same(row, replies.map((entry) => entry.body.text), [TEXT.LINKED], `${user}'s link`);
}

/** A card activity: its JSON and its id, or undefined. */
function cardOf(entry) {
  const attachments = entry?.body?.attachments ?? [];
  const content = attachments.find((attachment) => attachment?.contentType === CARD_TYPE)?.content;
  if (!content) return undefined;
  const id = content.body?.find((block) => block.type === "ActionSet")?.actions?.[0]?.data?.c;
  if (typeof id === "string" && !state.cardIds.includes(id)) {
    state.cardIds.push(id);
    saveState();
  }
  return { content, id, attachments };
}
const pendingEgress = (domain) => actions().find((action) => action.kind === "sandbox_egress" && action.egress?.domain === domain && action.status === "pending");
/**
 * A turn's activities: the reply (text, never an attachment) and, when there is one, the card as its own activity right
 * after it (an attachment, no text). Anything else fails the row.
 */
function turnOf(row, replies, what) {
  const [reply, cardEntry, ...rest] = replies;
  if (!reply || rest.length) F(row, `${what}: ${replies.length} activities, want the reply and at most a card: ${JSON.stringify(replies.map((entry) => entry.body))}`);
  if (typeof reply.body.text !== "string" || !reply.body.text || reply.body.attachments !== undefined) F(row, `${what}: the first activity isn't the reply text alone: ${JSON.stringify(reply.body)}`);
  if (!cardEntry) return { reply };
  const card = cardOf(cardEntry);
  if (!card || cardEntry.body.text !== undefined || card.attachments.length !== 1) F(row, `${what}: the second activity isn't one card alone: ${JSON.stringify(cardEntry.body)}`);
  if (cardEntry.conversationId !== reply.conversationId) F(row, `${what}: the card went to another conversation`);
  return { reply, cardEntry, card };
}
/** A domain asked for in the person's 1:1 chat (or another conversation): the reply, its card and the approval. */
async function ask(row, aad, domain, { conv, type = "personal", trigger = "Q-NET-DOMAIN" } = {}) {
  const replies = await say(row, conv ?? dmOf(aad), type, aad, `${trigger} ${domain}`);
  const turn = turnOf(row, replies, `the reply to a network ask for ${domain}`);
  const action = pendingEgress(domain);
  if (!action) F(row, `no pending approval for ${domain}: the turn raised none (${turn.reply.body.text})`);
  return { ...turn, action };
}
/**
 * A card asked for and pressed (Approve) while the admin write lock is held, as in C11: a provider-key removal waits on
 * Pi's auth.json lock, which this holds. `meanwhile` runs while the press waits; then the lock is let go.
 */
async function pressBehindAdminLock(row, domain, meanwhile) {
  const piLock = join(RUNTIME, "pi-agent", "auth.json.lock");
  const c = await ask(row, AAD.A, domain);
  if (!c.card) F(row, "no card");
  await ensureList(row);
  mkdirSync(piLock);
  try {
    const removal = call("DELETE", "/admin/auth/openai", as("user-a", "admin"));
    await sleep(500);
    const before = await snapshot();
    const pressing = post(pressActivity({ conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "approve" }));
    await sleep(700);
    same(row, approval(c.action.id).status, "pending", "the approval while the press waits (the row's control)");
    await meanwhile();
    rmdirSync(piLock);
    const res = await pressing;
    await removal;
    return { c, res, before };
  } finally {
    if (existsSync(piLock)) rmdirSync(piLock);
  }
}
/** The time a card shows: minutes, UTC (as the gateway's teamsCardTime). */
const cardTime = (at) => `${new Date(at).toISOString().slice(0, 16).replace("T", " ")} UTC`;
/** An "Approved at"/"Rejected at" answer, at a time within the last two minutes. */
function decidedText(row, text, word, what) {
  const match = new RegExp(`^${word} at (\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d) UTC\\.$`).exec(String(text));
  if (!match) F(row, `${what}: ${JSON.stringify(text)} isn't "${word} at <time> UTC."`);
  const at = Date.parse(`${match[1].replace(" ", "T")}:00Z`);
  if (!(at <= Date.now() && Date.now() - at < 2 * 60_000)) F(row, `${what}: the time ${match[1]} isn't now`);
}

if (PHASE === "main") {
  setAdvanced(false);
  // No list until L1 is done: a link code is a message too, and a message row pushes one.
  autoList = false;
  // --- Links: A and B to Admins, L to a User with no agent of their own (O stays unlinked) ---
  await link("setup", AAD.A, "user-a", "admin");
  await link("setup", AAD.B, "user-b", "admin");
  await link("setup", AAD.L, "user-l", "user");
  await link("setup", AAD.E, "user-e", "admin");

  // L1: no list at all (none was ever pushed): the linked Admin's turn gets no card; the reply is the Console line.
  {
    if (existsSync(adminsFile())) F("L1", "an Admin list file before any push (the row's control)");
    const domain = "l1-nolist.example.org";
    const { reply, cardEntry, action } = await ask("L1", AAD.A, domain);
    if (cardEntry) F("L1", `a card with no Admin list: ${JSON.stringify(cardEntry.body)}`);
    same("L1", reply.body.text, `NETWORK-ASKED ${domain} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, "the reply with no list");
    same("L1", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
    autoList = true;
  }

  // C1: the linked Admin's own turn asks for a domain: one card.
  const d1 = "c1-pkgs.example.org";
  const c1 = await ask("C1", AAD.A, d1);
  {
    const { reply, cardEntry, card, action } = c1;
    // The card is its own activity, right after the reply; the reply holds no attachment (turnOf checks both).
    if (!card) F("C1", `no card after the linked Admin's reply: ${JSON.stringify(reply.body)}`);
    if (cardEntry.id === reply.id) F("C1", "the card and the reply are one activity");
    same("C1", [card.content.type, card.content.version, card.content.$schema], ["AdaptiveCard", "1.5", "http://adaptivecards.io/schemas/adaptive-card.json"], "the card's type and version");
    if (!/^[0-9a-f]{32}$/.test(card.id)) F("C1", `the card's id isn't 32 hex: ${card.id}`);
    const listed = (await call("GET", "/admin/approvals", as("user-a", "admin"))).json?.actions?.find((entry) => entry.id === action.id);
    if (!listed) F("C1", "the approval isn't on the Console's list");
    const button = (title, d) => ({ type: "Action.Execute", title, verb: "mindstone.approval", data: { c: card.id, d }, fallback: { type: "Action.Submit", title, data: { c: card.id, d } } });
    // Exactly the title, the summary the Console's list shows, the domain and the agent: nothing else (C12 too).
    same("C1", card.content.body, [
      { type: "TextBlock", text: "Let the sandbox reach a domain", weight: "Bolder", wrap: true },
      { type: "FactSet", facts: [{ title: "Request", value: listed.summary }, { title: "Domain", value: d1 }, { title: "Agent", value: "default" }] },
      { type: "ActionSet", actions: [button("Approve", "approve"), button("Reject", "reject")] },
    ], "the card's body");
    if (JSON.stringify([reply.body, cardEntry.body]).includes("install the report")) F("C1", "the model's reason is in the reply or on the card");
    if (reply.body.text.includes(card.id)) F("C1", "the card id is in the reply text");
    // The reply as TEAMS_SETUP.md says: the model's text, then the approval line; one approval, so no count line.
    same("C1", reply.body.text, `NETWORK-ASKED ${d1} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, "the reply's text");
    same("C1", [reply.conversationId, cardEntry.conversationId], [dmOf(AAD.A), dmOf(AAD.A)], "the conversation the reply and the card went to");
    const record = cards()[card.id];
    same("C1", record && { approvalId: record.approvalId, conversationId: record.conversationId, holder: record.holder, activityId: record.activityId, usedAt: record.usedAt },
      { approvalId: action.id, conversationId: dmOf(AAD.A), holder: AAD.A, activityId: cardEntry.id, usedAt: undefined }, "the cards.json record (the card activity's id, not the reply's)");
    if (!(Date.now() - Date.parse(record.issuedAt) < 60_000)) F("C1", `the card's issuedAt isn't now: ${record.issuedAt}`);
    same("C1", (statSync(cardsPath).mode & 0o777).toString(8), "600", "the cards file's mode");
    state.c1 = { cardId: card.id, approvalId: action.id, activityId: cardEntry.id, text: reply.body.text, domain: d1 };
    saveState();
  }
  const consoleLine = (text, domain) => text.split(domain).join("<D>");
  const linkedText = consoleLine(c1.reply.body.text, d1);

  // C2: no card for an owner with no link, a linked User, or a kind with no card; the Console line the same.
  {
    const cardsBefore = Object.keys(cards()).length;
    // An owner with no link gets the link line; a linked User (they have linked; deciding here needs an Admin) doesn't.
    for (const [who, aad, domain, hint] of [["an owner with no link", AAD.O, "c2-owner.example.org", true], ["a linked User", AAD.L, "c2-user.example.org", false]]) {
      const { reply, cardEntry, action } = await ask("C2", aad, domain);
      if (cardEntry) F("C2", `${who} got a card: ${JSON.stringify(cardEntry.body)}`);
      same("C2", consoleLine(reply.body.text, domain), hint ? `${linkedText}\n\n${TEXT.HINT}` : linkedText, `${who}'s reply (the Console line${hint ? ", then the link line" : " alone"})`);
      same("C2", (await consoleDecide(action.id, "reject")).status, 200, `rejecting ${who}'s approval in the Console`);
    }
    const memory = turnOf("C2", await dm("C2", AAD.A, "Q-MEMORY-ONLY c2-note"), "the memory-only turn");
    if (!actions().some((action) => action.kind === "memory_write" && action.memory?.path === "c2-note.md" && action.status === "pending")) F("C2", "the memory-only turn raised no memory approval (the row's control)");
    if (memory.cardEntry) F("C2", `a card for a memory proposal: ${JSON.stringify(memory.cardEntry.body)}`);
    if (memory.reply.body.text.includes(TEXT.HINT)) F("C2", "the link line on a linked Admin's reply");
    // C2g: a linked Admin who isn't an owner, in a group chat, raising a calendar change (a kind with a card): no card,
    // as for any non-owner turn.
    const mutationsBefore = actions().filter((action) => action.kind === "connector_mutation").length;
    const group = turnOf("C2g", await say("C2g", GROUP, "group", AAD.E, "Q-CAL-ONLY c2g"), "a non-owner's group turn");
    const raised = actions().filter((action) => action.kind === "connector_mutation").slice(mutationsBefore);
    same("C2g", raised.map((action) => [action.status, action.mutation?.data?.note]), [["pending", "CALMARK-c2g"]], "the calendar approval the group turn raised (the row's control)");
    if (group.cardEntry) F("C2g", `a card on a non-owner's turn: ${JSON.stringify(group.cardEntry.body)}`);
    if (group.reply.body.text.includes(TEXT.HINT)) F("C2g", "the link line on a non-owner's turn");
    same("C2g", (await consoleDecide(raised[0].id, "reject")).status, 200, "rejecting it in the Console");
    same("C2", Object.keys(cards()).length, cardsBefore, "cards made for the replies with no card");
  }

  // A card in the owner channel (C4, C7's reject) and one for C8/C9b.
  const d2 = "c4-chan.example.org";
  const c2 = await ask("C4", AAD.A, d2, { conv: CHANNEL, type: "channel" });
  if (!c2.card) F("C4", `no card in the owner channel's reply: ${JSON.stringify(c2.reply.body)}`);
  same("C4", cards()[c2.card.id]?.conversationId, CHANNEL, "the channel card's conversation");
  const d3 = "c9b-console.example.org";
  const c3 = await ask("C9b", AAD.A, d3);
  if (!c3.card) F("C9b", "no card");

  // C3: verification. Each press would decide (reject the holder's own card, in its conversation) if it got through.
  {
    // The status file is written in place (core runtime-status.ts), so a read can land on it half written: read again.
    const status = () => {
      for (let i = 0; ; i++) {
        try {
          return JSON.parse(readFileSync(join(DATA, "connectors", "teams", "status.json"), "utf8"));
        } catch (error) {
          if (i >= 50) throw error;
        }
      }
    };
    const good = { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "reject" };
    const rows = [
      ["no bearer", pressActivity(good), { omit: true }, 401, "missing bearer token"],
      ["a bad signature", pressActivity(good), { rogue: true }, 401, "token signature invalid"],
      ["an expired token", pressActivity(good), { exp: Math.floor(Date.now() / 1000) - 3600, nbf: Math.floor(Date.now() / 1000) - 7200 }, 401, "token expired"],
      ["a serviceurl claim that differs", pressActivity(good), { serviceUrl: `${STUB}/elsewhere/` }, 401, "token serviceUrl does not match the activity"],
      ["a channel that isn't msteams", { ...pressActivity(good), channelId: "slack" }, {}, 403, "signing key not endorsed for this channel"],
      ["another tenant", (() => { const act = pressActivity(good); return { ...act, conversation: { ...act.conversation, tenantId: "ffffffff-0000-4000-8000-000000000000" }, channelData: { tenant: { id: "ffffffff-0000-4000-8000-000000000000" } } }; })(), {}, 403, "activity tenant is not the configured tenant"],
      ["a serviceUrl not allowlisted", { ...pressActivity(good), serviceUrl: `${STUB}/not-listed/` }, {}, 403, "activity serviceUrl is not allowlisted"],
    ];
    for (const [label, act, jwt, code, reason] of rows) {
      const before = await snapshot();
      const counted = status().rejectedCount ?? 0;
      const res = await press("C3", { activity: act }, jwt);
      same("C3", res.status, code, `${label}: the status`);
      if (res.body?.value) F("C3", `${label}: answered with a card`);
      await unchanged("C3", before, label);
      // The path ran: the connector counted this refusal, for this reason (the status file is written at most once a second).
      let seen;
      for (let i = 0; i < 30; i++) {
        seen = status();
        if ((seen.rejectedCount ?? 0) > counted && seen.lastRejectReason === reason) break;
        await sleep(100);
      }
      if (!((seen.rejectedCount ?? 0) > counted && seen.lastRejectReason === reason)) F("C3", `${label}: the refusal wasn't counted for "${reason}": ${JSON.stringify({ rejectedCount: seen.rejectedCount, lastRejectReason: seen.lastRejectReason })}`);
    }
    same("C3", approval(c1.action.id).status, "pending", "the approval after the refused presses");
  }

  // C4: another person in the same channel, and the holder from another conversation.
  {
    const notHolder = "not the card's holder, or not its conversation";
    let before = await snapshot();
    let res = await press("C4", { conv: CHANNEL, type: "channel", aad: AAD.B, cardId: c2.card.id, choice: "reject" });
    answeredWith("C4", res, TEXT.NOT_YOURS, "another Admin pressing the holder's card in the channel");
    // C15: an early refusal is audited: why, where and who pressed, never the card's id.
    await unchanged("C15", before, "another Admin's press", { refusal: { reason: notHolder, conversation: CHANNEL, sender: AAD.B } });
    before = await snapshot();
    res = await press("C4", { conv: GROUP, type: "group", aad: AAD.A, cardId: c1.card.id, choice: "reject" });
    answeredWith("C4", res, TEXT.NOT_YOURS, "the holder pressing from another conversation");
    await unchanged("C4", before, "the holder's press from another conversation", { refusal: { reason: notHolder, conversation: GROUP, sender: AAD.A } });
  }

  // C5: the holder demoted (the role the Console signs), then unlinked.
  {
    same("C5", (await call("GET", "/user/teams/link", as("user-a", "user"))).status, 200, "the demote (the link read with role user)");
    let before = await snapshot();
    let res = await press("C5", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "reject" });
    answeredWith("C5", res, TEXT.ADMIN_ONLY, "a demoted holder");
    await unchanged("C5", before, "a demoted holder's press", { refusal: { reason: "the sender isn't linked to an Admin", conversation: dmOf(AAD.A), sender: AAD.A } });
    same("C5", (await call("GET", "/user/teams/link", as("user-a", "admin"))).status, 200, "the promote back");
    same("C5", (await call("DELETE", "/user/teams/link", as("user-a", "admin"))).json?.removed, true, "the unlink");
    before = await snapshot();
    res = await press("C5", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "reject" });
    answeredWith("C5", res, TEXT.ADMIN_ONLY, "an unlinked holder");
    await unchanged("C5", before, "an unlinked holder's press", { refusal: { reason: "the sender isn't linked to an Admin", conversation: dmOf(AAD.A), sender: AAD.A } });
    await link("C5", AAD.A, "user-a", "admin");
  }

  // C6: Approve without the advanced-settings permission: a message, the card kept; then the same card again, with it
  // (C7 presses the same card id).
  {
    const before = await snapshot();
    const res = await press("C6", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "approve" });
    messageAnswer("C6", res, TEXT.ADVANCED, "Approve without the permission");
    await sleep(400);
    const after = await snapshot();
    same("C6", [after.actions === before.actions, after.allow, after.proxy, after.decided, after.edits, after.sent - before.sent], [true, before.allow, before.proxy, before.decided, before.edits, 0], "what the refusal changed");
    const added = audits().slice(before.audit);
    same("C6", added.map(({ at: _at, ts: _ts, ...line }) => line), [{ userId: "user-a", action: "refused", status: 403, reason: "advanced", approvalId: c1.action.id, decision: "approve", via: "teams", conversation: dmOf(AAD.A) }], "the refusal's audit line");
  }
  setAdvanced(true);

  // C7: Approve, as the Console's route does.
  {
    const before = await snapshot();
    const res = await press("C7", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "approve" });
    same("C7", res.status, 200, "the press");
    decidedText("C7", res.text, "Approved", "the invoke's answer");
    answeredWith("C7", res, res.text, "the invoke's answer");
    const decided = approval(c1.action.id);
    same("C7", [decided.status, decided.decidedBy, decided.decidedVia], ["approved", "console:user-a", "teams"], "the approval record");
    same("C7", res.text, `Approved at ${cardTime(decided.decidedAt)}.`, "the answer's time (the decision's minute)");
    same("C7", allowList(), [d1], "sandbox.egress.allow");
    same("C7", proxyAllow(), [d1], "the egress proxy's allow file");
    const added = audits().slice(before.audit).map(({ at: _at, ts: _ts, ...line }) => line);
    same("C7", added, [{ userId: "user-a", action: "approval_approved", approvalId: c1.action.id, kind: "sandbox_egress", connector: c1.action.connectorId, domain: d1, via: "teams", conversation: dmOf(AAD.A) }], "the audit lines");
    const events = decidedEvents(c1.action.id);
    same("C7", events.length, 1, "approval_decided transcript events");
    if (!/^approval approved: sandbox_egress \S+ \u2014 .* \(from Teams\)$/.test(events[0].entry.text)) F("C7", `the transcript event: ${events[0].entry.text}`);
    if (!cards()[c1.card.id]?.usedAt) F("C7", "the card wasn't marked used");
    let edits = [];
    for (let i = 0; i < 30 && edits.length === 0; i++) {
      edits = (await editList()).slice(before.edits);
      if (!edits.length) await sleep(100);
    }
    same("C7", edits.length, 1, "edits of the card's activity");
    same("C7", [edits[0].conversationId, edits[0].activityId, edits[0].body.id, edits[0].body.type], [dmOf(AAD.A), c1.cardEntry.id, c1.cardEntry.id, "message"], "the edit's target (the card's own activity)");
    if (edits.some((edit) => edit.activityId === c1.reply.id)) F("C7", "the reply's text activity was edited");
    same("C7", edits[0].body.attachments, [{ contentType: CARD_TYPE, content: { type: "AdaptiveCard", $schema: "http://adaptivecards.io/schemas/adaptive-card.json", version: "1.5", body: [{ type: "TextBlock", text: res.text, wrap: true }] } }], "the edited card (the outcome only, no summary)");
    if (JSON.stringify(edits[0].body).includes(decided.summary) || JSON.stringify(edits[0].body).includes(d1)) F("C7", "the edit carries the summary or the domain");
    same("C7", (await sentList()).length, before.sent, "replies sent for an Action.Execute press");
    const detail = await call("GET", `/admin/approvals/${c1.action.id}`, as("user-a", "admin"));
    same("C7", [detail.status, detail.json?.action?.status, detail.json?.action?.decidedVia], [200, "approved", "teams"], "GET /admin/approvals/<id>");
    state.c1.decidedAt = decided.decidedAt;
    saveState();
  }
  // C7: a Reject, in the channel.
  {
    const before = await snapshot();
    const res = await press("C7", { conv: CHANNEL, type: "channel", aad: AAD.A, cardId: c2.card.id, choice: "reject" });
    decidedText("C7", res.text, "Rejected", "the reject's answer");
    answeredWith("C7", res, res.text, "the reject's answer");
    const decided = approval(c2.action.id);
    same("C7", [decided.status, decided.decidedBy, decided.decidedVia], ["rejected", "console:user-a", "teams"], "the rejected record");
    same("C7", allowList(), [d1], "sandbox.egress.allow after the reject");
    same("C7", audits().slice(before.audit).map(({ at: _at, ts: _ts, ...line }) => line), [{ userId: "user-a", action: "approval_rejected", approvalId: c2.action.id, kind: "sandbox_egress", connector: c2.action.connectorId, domain: d2, via: "teams", conversation: CHANNEL }], "the reject's audit lines");
    const events = decidedEvents(c2.action.id);
    if (events.length !== 1 || !/^approval rejected: sandbox_egress \S+ \u2014 .* \(from Teams\)$/.test(events[0].entry.text)) F("C7", `the reject's transcript event: ${JSON.stringify(events.map((e) => e.entry.text))}`);
    let edits = [];
    for (let i = 0; i < 30 && edits.length === 0; i++) {
      edits = (await editList()).slice(before.edits);
      if (!edits.length) await sleep(100);
    }
    same("C7", edits.map((edit) => [edit.conversationId, edit.activityId, edit.body.attachments?.[0]?.content?.body]), [[CHANNEL, c2.cardEntry.id, [{ type: "TextBlock", text: res.text, wrap: true }]]], "the reject's edit (the card's own activity)");
    same("C7", (await call("GET", `/admin/approvals/${c2.action.id}`, as("user-a", "admin"))).json?.action?.decidedVia, "teams", "GET /admin/approvals/<id> for the reject");
  }

  // C8: replay and forgery.
  {
    const usedText = `Already approved at ${cardTime(state.c1.decidedAt)}.`;
    let before = await snapshot();
    const id = `act-${randomUUID()}`;
    let res = await press("C8", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c1.card.id, choice: "approve", id });
    answeredWith("C8", res, usedText, "a used card");
    await unchanged("C8", before, "a used card");
    before = await snapshot();
    res = await press("C8", { activity: res.activity });
    answeredWith("C8", res, REDELIVERED, "the same activity again");
    await unchanged("C8", before, "the same activity again");
    before = await snapshot();
    const unknown = randomBytes(16).toString("hex");
    state.forged.push(unknown);
    saveState();
    res = await press("C8", { conv: dmOf(AAD.A), aad: AAD.A, cardId: unknown, choice: "approve" });
    answeredWith("C8", res, TEXT.UNKNOWN, "an unknown card id");
    await unchanged("C8", before, "an unknown card id", { refusal: { reason: "a card this gateway didn't post", conversation: dmOf(AAD.A), sender: AAD.A } });
    // Data that isn't a card id and a choice: no card action at all, a plain 200 (on a card that is still pending).
    for (const [label, data] of [["a short id", { c: c3.card.id.slice(0, 31), d: "reject" }], ["an id that isn't hex", { c: `${c3.card.id.slice(0, 31)}g`, d: "reject" }], ["a choice that isn't approve or reject", { c: c3.card.id, d: "maybe" }], ["no choice", { c: c3.card.id }]]) {
      before = await snapshot();
      res = await press("C8", { conv: dmOf(AAD.A), aad: AAD.A, data });
      same("C8", [res.status, res.body], [200, null], `${label}: the answer`);
      await unchanged("C8", before, label);
    }
    same("C8", approval(c3.action.id).status, "pending", "the card's approval after the forged data");
  }

  // L2: a list without the linked Admin, their link still admin: after one push, no card and a refused press.
  {
    const c = await ask("L2", AAD.A, "l2-delisted.example.org");
    if (!c.card) F("L2", "no card with the Admin on the list (the row's control)");
    const pushed = await pushList({ admins: LIST_ADMINS.filter((id) => id !== "user-a") });
    same("L2", pushed.status, 200, `the list without user-a: ${pushed.text}`);
    same("L2", JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8")).links[AAD.A]?.role, "admin", "user-a's link role (still admin)");
    const before = await snapshot();
    const res = await press("L2", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "reject" });
    answeredWith("L2", res, TEXT.ADMIN_ONLY, "a press by an Admin the list no longer holds");
    await unchanged("L2", before, "a press by an Admin the list no longer holds", { refusal: { reason: "the Console's Admin list doesn't hold the sender", conversation: dmOf(AAD.A), sender: AAD.A } });
    const turn = await ask("L2", AAD.A, "l2-delisted-post.example.org");
    if (turn.cardEntry) F("L2", `a card for an Admin the list no longer holds: ${JSON.stringify(turn.cardEntry.body)}`);
    same("L2", (await pushList()).status, 200, "the list with user-a again");
    for (const action of [c.action, turn.action]) same("L2", (await consoleDecide(action.id, "reject")).status, 200, "rejecting them in the Console");
  }

  // L9: any signed request refreshes the caller's link role, not only the link's own routes.
  {
    const role = () => JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8")).links[AAD.A]?.role;
    same("L9", role(), "admin", "user-a's link role before (the row's control)");
    await call("GET", "/admin/approvals", as("user-a", "user"));
    same("L9", role(), "user", "user-a's link role after a signed request with role user");
    const demoted = await ask("L9", AAD.A, "l9-refresh.example.org");
    if (demoted.cardEntry) F("L9", `a card after the role went to user: ${JSON.stringify(demoted.cardEntry.body)}`);
    await call("GET", "/admin/approvals", as("user-a", "admin"));
    same("L9", role(), "admin", "user-a's link role after a signed request with role admin");
    same("L9", (await consoleDecide(demoted.action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // L10: a chat signature never refreshes a link's role. One is accepted on GET /v1/models and can be replayed in its
  // window, so a captured one from before a demotion must not set the role back.
  {
    const role = () => JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8")).links[AAD.A]?.role;
    same("L10", role(), "admin", "user-a's link role before (the row's control)");
    const headers = { authorization: `Bearer ${process.env.TC_GATEWAY_TOKEN}`, "x-mindstone-user-id": "user-a", "x-mindstone-user-role": "user" };
    const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name)));
    const res = await fetch(`${BASE}/v1/models`, { headers: { ...headers, ...signedHeaders({ privateKey, headers: identity, scope: "chat", model: "mindstone/default" }) } });
    const text = await res.text();
    // The path ran: the identity check took the chat signature (the refresh runs right after it, before any route), and
    // the route answered (this smoke keeps the OpenAI-compatible routes off, so a 404 "disabled").
    same("L10", [res.status, /identity_/.test(text), /disabled/.test(text)], [404, false, true], `a chat-signed GET /v1/models as user-a with role user (${text.slice(0, 200)})`);
    same("L10", role(), "admin", "user-a's link role after a chat-signed request with role user");
  }


  // L12: a clock stepped back. In process, through core: a list received at T, read at T-60 s (the clock went back a
  // minute) is stale; at T-4 s it counts (the 5 s slack); at T+10 s it counts; past its life it's stale.
  {
    const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
    const dir = join(UNIT_DIR, "clock-data");
    mkdirSync(dir, { recursive: true });
    const T = new Date();
    const taken = core.acceptTeamsAdminList(dir, { purpose: LIST_PURPOSE, sequence: 1, issuedAt: T.toISOString(), admins: ["user-a"] }, T);
    same("L12", taken, { ok: true, sequence: 1 }, "the list, taken at T");
    const offsets = [-60_000, -4_000, 10_000, 3 * 60_000 + 1_000];
    const at = (ms) => new Date(T.getTime() + ms);
    same("L12", offsets.map((ms) => core.teamsAdminListSays(dir, "user-a", at(ms))), ["stale", "yes", "yes", "stale"], "teamsAdminListSays at T-60 s, T-4 s, T+10 s, past its life");
    same("L12", offsets.map((ms) => core.teamsAdminListStatus(dir, at(ms)).fresh), [false, true, true, false], "teamsAdminListStatus at the same times");
    // A card issued 60 s ahead of the clock (a test fixture in cards.json): expired, nothing changed.
    const c = await ask("L12", AAD.A, "l12-ahead.example.org");
    if (!c.card) F("L12", "no card");
    const file = JSON.parse(readFileSync(cardsPath, "utf8"));
    file.cards[c.card.id].issuedAt = new Date(Date.now() + 60_000).toISOString();
    writeFileSync(cardsPath, `${JSON.stringify(file, null, 2)}\n`);
    const before = await snapshot();
    const res = await press("L12", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "reject" });
    answeredWith("L12", res, TEXT.EXPIRED, "a card issued 60 s ahead of the clock");
    await unchanged("L12", before, "a card issued 60 s ahead of the clock");
    same("L12", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // L13: an older signature never changes a role. The gateway has been up far longer than the 20 s offset (its restart
  // rule refuses signatures from before its start), and a request signature may be 30 s old.
  {
    for (const [label, path] of [["any signed request", "/admin/approvals"], ["the link's own route", "/user/teams/link"]]) {
      same("L13", linkRole(AAD.A), "admin", `${label}: user-a's link role before (the row's control)`);
      await call("GET", path, as("user-a", "user"));
      same("L13", linkRole(AAD.A), "user", `${label}: after a request with role user, signed now`);
      const older = await call("GET", path, as("user-a", "admin"), undefined, { ts: Math.floor(Date.now() / 1000) - 20 });
      if (/identity_/.test(older.text)) F("L13", `${label}: the 20 s old signature was refused, so the row can't tell: ${older.text.slice(0, 200)}`);
      same("L13", linkRole(AAD.A), "user", `${label}: after a request with role admin signed 20 s earlier`);
      await call("GET", path, as("user-a", "admin"));
      same("L13", linkRole(AAD.A), "admin", `${label}: after a request with role admin, signed now`);
    }
  }

  // L14: a live code follows a demotion. Issued while user-x was an Admin, redeemed after a signed request demoted
  // them: the new link is a User's, and their owner turn gets no card (the list holds user-x: the role alone decides).
  {
    const issued = await call("POST", "/user/teams/link-code", as("user-x", "admin"));
    if (issued.status !== 200 || !issued.json?.code) F("L14", `a code for user-x: ${issued.status} ${issued.text}`);
    await call("GET", "/admin/approvals", as("user-x", "user"));
    same("L14", (await dm("L14", AAD.G, issued.json.code)).map((entry) => entry.body.text), [TEXT.LINKED], "redeeming the code after the demotion");
    same("L14", linkRole(AAD.G), "user", "the new link's role");
    const domain = "l14-code.example.org";
    const { reply, cardEntry, action } = await ask("L14", AAD.G, domain);
    if (cardEntry) F("L14", `a card for a link made with a code from before a demotion: ${JSON.stringify(cardEntry.body)}`);
    same("L14", reply.body.text, `NETWORK-ASKED ${domain} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, "the reply");
    same("L14", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // L11: checked again under the admin write lock. The lock is held as in C11 (a provider-key removal waiting on Pi's
  // auth.json lock); the press waits behind it; the Admin is taken off the list meanwhile; the lock is let go.
  {
    const pressBehindTheLock = (domain, delist) => pressBehindAdminLock("L11", domain, delist ? async () => same("L11", (await pushList({ admins: LIST_ADMINS.filter((id) => id !== "user-a") })).status, 200, "the list without user-a, while the press waits") : async () => {});
    const { c, res, before } = await pressBehindTheLock("l11-delisted.example.org", true);
    messageAnswer("L11", res, TEXT.ADMIN_ONLY, "a press whose Admin left the list while it waited");
    await sleep(400);
    same("L11", [approval(c.action.id).status, allowList().includes("l11-delisted.example.org"), decidedEvents(c.action.id).length, (await editList()).length - before.edits], ["pending", false, 0, 0], "what the refused decision changed");
    same("L11", audits().slice(before.audit).filter((line) => line.via === "teams").map(({ at: _at, ts: _ts, ...line }) => line), [{ userId: "user-a", action: "refused", status: 403, reason: "not_allowed", approvalId: c.action.id, decision: "approve", via: "teams", conversation: dmOf(AAD.A) }], "the refusal's audit line");
    same("L11", (await pushList()).status, 200, "the list with user-a again");
    // The control: the same, with them still listed, is decided.
    const control = await pressBehindTheLock("l11-listed.example.org", false);
    decidedText("L11", control.res.body?.value?.body?.[0]?.text, "Approved", "the same press with user-a still listed");
    same("L11", approval(control.c.action.id).status, "approved", "the control's approval");
    same("L11", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting the refused one in the Console");
  }

  // L15: out of order, same role. The newest signature seen for an account decides, even when an older one is the first
  // to carry a different role. The link's stored roleSignedAt is first made older than the 10 s offset, so only the
  // newest signature seen (not the stored time) can keep the older request out.
  {
    const storedAt = () => JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8")).links[AAD.A]?.roleSignedAt;
    same("L15", linkRole(AAD.A), "admin", "user-a's link role before (the row's control)");
    const wait = (storedAt() ?? 0) + 13 - Date.now() / 1000;
    if (wait > 0) await sleep(wait * 1000);
    await call("GET", "/admin/approvals", as("user-a", "admin"));
    const stored = storedAt();
    const older = Math.floor(Date.now() / 1000) - 10;
    if (!(stored === undefined || stored < older)) F("L15", `the link's stored roleSignedAt (${stored}) isn't older than the older request (${older}): the row can't tell`);
    const res = await call("GET", "/admin/approvals", as("user-a", "user"), undefined, { ts: older });
    if (/identity_/.test(res.text)) F("L15", `the 10 s old signature was refused: ${res.text.slice(0, 200)}`);
    same("L15", linkRole(AAD.A), "admin", "after admin signed now, then user signed 10 s earlier");
    // Mirrored: user now, then admin 10 s earlier: stays user.
    await call("GET", "/admin/approvals", as("user-a", "user"));
    same("L15", linkRole(AAD.A), "user", "after user signed now");
    await call("GET", "/admin/approvals", as("user-a", "admin"), undefined, { ts: Math.floor(Date.now() / 1000) - 10 });
    same("L15", linkRole(AAD.A), "user", "after admin signed 10 s earlier");
    await call("GET", "/admin/approvals", as("user-a", "admin"));
    same("L15", linkRole(AAD.A), "admin", "restored: admin signed now");
  }

  // L16: a late link-code request. user-y is a User now (a request signed now); a link-code request as an Admin, signed
  // 10 s earlier, arrives after: the code takes the newest signed role, so the link is a User's and there is no card.
  // (The other order, a code issued as an Admin and then a demotion before it is redeemed, is L14.)
  {
    await call("GET", "/admin/approvals", as("user-y", "user"));
    const issued = await call("POST", "/user/teams/link-code", as("user-y", "admin"), undefined, { ts: Math.floor(Date.now() / 1000) - 10 });
    if (issued.status !== 200 || !issued.json?.code) F("L16", `a code for user-y from the older request: ${issued.status} ${issued.text}`);
    same("L16", (await dm("L16", AAD.H, issued.json.code)).map((entry) => entry.body.text), [TEXT.LINKED], "redeeming the code");
    same("L16", linkRole(AAD.H), "user", "the new link's role");
    const domain = "l16-late-code.example.org";
    const { reply, cardEntry, action } = await ask("L16", AAD.H, domain);
    if (cardEntry) F("L16", `a card for a link made with a code from an older request: ${JSON.stringify(cardEntry.body)}`);
    same("L16", reply.body.text, `NETWORK-ASKED ${domain} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, "the reply");
    same("L16", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // L18: a demotion that couldn't reach the codes (the links file's folder is read-only for that one request, so the
  // refresh can't write): the code is still an Admin's, and redeeming it takes the role signed after it was issued.
  {
    const teamsDir = join(DATA, "connectors", "teams");
    const issued = await call("POST", "/user/teams/link-code", as("user-w", "admin"));
    if (issued.status !== 200 || !issued.json?.code) F("L18", `a code for user-w: ${issued.status} ${issued.text}`);
    await sleep(1_200); // the demotion is signed in a later second than the code
    chmodSync(teamsDir, 0o500);
    try {
      await call("GET", "/admin/approvals", as("user-w", "user"));
    } finally {
      chmodSync(teamsDir, 0o700);
    }
    const codes = Object.values(JSON.parse(readFileSync(join(teamsDir, "links.json"), "utf8")).codes).filter((entry) => entry.userId === "user-w");
    same("L18", codes.map((entry) => entry.role), ["admin"], "user-w's code after the demotion that couldn't be written (the row's control)");
    same("L18", (await dm("L18", AAD.I, issued.json.code)).map((entry) => entry.body.text), [TEXT.LINKED], "redeeming the code");
    same("L18", linkRole(AAD.I), "user", "the new link's role (the later signed one)");
    const domain = "l18-unwritten.example.org";
    const { cardEntry, action } = await ask("L18", AAD.I, domain);
    if (cardEntry) F("L18", `a card for a link that took the code's stale role: ${JSON.stringify(cardEntry.body)}`);
    same("L18", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // L18b: L18 in one second. The code is asked as an Admin and the demotion is signed in the same second (the code's
  // own signedAt), with the links file's folder read-only for the demotion: the redeemed link is still a User's.
  {
    const teamsDir = join(DATA, "connectors", "teams");
    const second = Math.floor(Date.now() / 1000);
    const issued = await call("POST", "/user/teams/link-code", as("user-u", "admin"), undefined, { ts: second });
    if (issued.status !== 200 || !issued.json?.code) F("L18b", `a code for user-u: ${issued.status} ${issued.text}`);
    chmodSync(teamsDir, 0o500);
    try {
      const demoted = await call("GET", "/admin/approvals", as("user-u", "user"), undefined, { ts: second });
      if (/identity_/.test(demoted.text)) F("L18b", `the demotion's signature was refused: ${demoted.text.slice(0, 200)}`);
    } finally {
      chmodSync(teamsDir, 0o700);
    }
    const code = Object.values(JSON.parse(readFileSync(join(teamsDir, "links.json"), "utf8")).codes).filter((entry) => entry.userId === "user-u");
    same("L18b", code.map((entry) => [entry.role, entry.roleSignedAt]), [["admin", second]], "user-u's code after the same-second demotion that couldn't be written (the row's control)");
    same("L18b", (await dm("L18b", AAD.K, issued.json.code)).map((entry) => entry.body.text), [TEXT.LINKED], "redeeming the code");
    same("L18b", linkRole(AAD.K), "user", "the new link's role (the same-second demotion)");
  }

  // L20: a press waits on the admin write lock while the links file becomes unreadable (not JSON); the lock is let go.
  // The answer is that the card can't be acted on now, as a message, audited "unavailable", nothing applied.
  {
    const linksPath = join(DATA, "connectors", "teams", "links.json");
    let saved;
    let result;
    try {
      result = await pressBehindAdminLock("L20", "l20-unreadable.example.org", async () => {
        saved = readFileSync(linksPath, "utf8");
        writeFileSync(linksPath, "{ not json");
      });
    } finally {
      if (saved !== undefined) writeFileSync(linksPath, saved);
    }
    const { c, res, before } = result;
    messageAnswer("L20", res, T.TEAMS_CARD_UNAVAILABLE_TEXT, "a press whose links file couldn't be read while it waited");
    await sleep(400);
    same("L20", [approval(c.action.id).status, allowList().includes("l20-unreadable.example.org"), decidedEvents(c.action.id).length, (await editList()).length - before.edits], ["pending", false, 0, 0], "what the refused decision changed");
    same("L20", audits().slice(before.audit).filter((line) => line.via === "teams").map(({ at: _at, ts: _ts, ...line }) => line), [{ userId: "user-a", action: "refused", status: 403, reason: "unavailable", approvalId: c.action.id, decision: "approve", via: "teams", conversation: dmOf(AAD.A) }], "the refusal's audit line");
    same("L20", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // C9b: decided in the Console first.
  {
    const decided = await consoleDecide(c3.action.id, "approve");
    same("C9b", decided.status, 200, `the Console's approve: ${decided.text}`);
    const before = await snapshot();
    const res = await press("C9b", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c3.card.id, choice: "reject" });
    answeredWith("C9b", res, `Already approved at ${cardTime(approval(c3.action.id).decidedAt)}.`, "a card the Console decided");
    await unchanged("C9b", before, "a card the Console decided");
  }

  // C10: the Action.Submit fallback.
  {
    const d4 = "c10-submit.example.org";
    const c4 = await ask("C10", AAD.A, d4);
    if (!c4.card) F("C10", "no card");
    // A refusal first: the answer is a reply line.
    let before = await snapshot();
    const unknown = randomBytes(16).toString("hex");
    state.forged.push(unknown);
    saveState();
    let res = await press("C10", { conv: dmOf(AAD.A), aad: AAD.A, cardId: unknown, choice: "approve", form: "submit" });
    same("C10", [res.status, res.body], [200, null], "an Action.Submit press's HTTP answer");
    let replies = [];
    for (let i = 0; i < 50 && replies.length === 0; i++) {
      replies = (await sentList()).slice(before.sent);
      if (!replies.length) await sleep(100);
    }
    await sleep(300);
    replies = (await sentList()).slice(before.sent);
    same("C10", replies.map((entry) => [entry.conversationId, entry.body.text, entry.body.attachments]), [[dmOf(AAD.A), TEXT.UNKNOWN, undefined]], "the refusal's reply line");
    await unchanged("C10", before, "a refused Action.Submit press", { replies: 1, refusal: { reason: "a card this gateway didn't post", conversation: dmOf(AAD.A), sender: AAD.A } });
    before = await snapshot();
    res = await press("C10", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c4.card.id, choice: "approve", form: "submit" });
    same("C10", [res.status, res.body], [200, null], "the approve's HTTP answer");
    replies = [];
    for (let i = 0; i < 50 && replies.length === 0; i++) {
      replies = (await sentList()).slice(before.sent);
      if (!replies.length) await sleep(100);
    }
    await sleep(300);
    replies = (await sentList()).slice(before.sent);
    same("C10", replies.length, 1, "reply lines for the approve");
    decidedText("C10", replies[0].body.text, "Approved", "the approve's reply line");
    const decided = approval(c4.action.id);
    same("C10", [decided.status, decided.decidedVia], ["approved", "teams"], "the approval");
    const edits = (await editList()).slice(before.edits);
    same("C10", edits.map((edit) => [edit.activityId, edit.body.attachments?.[0]?.content?.body?.[0]?.text]), [[c4.cardEntry.id, replies[0].body.text]], "the edit (the card's own activity)");
  }

  // C13: a turn that raised three approvals: one card, and how many more wait.
  {
    const before = actions().length;
    const cardsBefore = Object.keys(cards()).length;
    const turn = turnOf("C13", await dm("C13", AAD.A, "Q-THREE-APPROVALS c13-three"), "the three-approval turn");
    const replies = [turn.reply];
    const raised = actions().slice(before);
    same("C13", raised.map((action) => [action.kind, action.status]).sort(), [["connector_mutation", "pending"], ["connector_mutation", "pending"], ["sandbox_egress", "pending"]], "the approvals the turn raised (the row's control)");
    if (!turn.card) F("C13", "no card");
    same("C13", Object.keys(cards()).length, cardsBefore + 1, "cards made");
    const more = T.teamsCardMoreText(2);
    same("C13", more, "2 more approvals are waiting in the Console's Approvals page.", "teamsCardMoreText(2)");
    same("C13", T.teamsCardMoreText(1), "1 more approval is waiting in the Console's Approvals page.", "teamsCardMoreText(1)");
    if (!replies[0].body.text.endsWith(`\n\n${more}`)) F("C13", `the reply doesn't end with the count: ${JSON.stringify(replies[0].body.text)}`);
    same("C13", replies[0].body.text.split(more).length, 2, "the count's line in the reply");
    for (const action of raised) same("C13", (await consoleDecide(action.id, "reject")).status, 200, "rejecting C13's approvals in the Console");
  }

  // C14: a card that was used is never used again, even with its approval pending (a test fixture sets usedAt, as a
  // decision that was later undone leaves it).
  {
    const c = await ask("C14", AAD.A, "c14-used.example.org");
    if (!c.card) F("C14", "no card");
    const usedAt = new Date(Date.now() - 60_000).toISOString();
    const file = JSON.parse(readFileSync(cardsPath, "utf8"));
    file.cards[c.card.id].usedAt = usedAt;
    writeFileSync(cardsPath, `${JSON.stringify(file, null, 2)}\n`);
    const before = await snapshot();
    const res = await press("C14", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "approve" });
    answeredWith("C14", res, `Already used at ${cardTime(usedAt)}. Decide it on the Console's Approvals page.`, "a used card with its approval pending");
    await unchanged("C14", before, "a used card with its approval pending");
    same("C14", approval(c.action.id).status, "pending", "the approval");
    same("C14", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting it in the Console");
  }

  // C16: in a shared conversation (the owner channel), a connector action's card shows what it does, never its data.
  {
    const before = actions().length;
    const turn = turnOf("C16", await say("C16", CHANNEL, "channel", AAD.A, "Q-CAL-ONLY c16"), "the owner channel's calendar turn");
    const raised = actions().slice(before);
    same("C16", raised.map((action) => [action.kind, action.mutation?.data?.note]), [["connector_mutation", "CALMARK-c16"]], "the approval the turn raised (the row's control)");
    if (!turn.card) F("C16", "no card in the owner channel");
    const facts = turn.card.content.body.find((block) => block.type === "FactSet")?.facts;
    same("C16", [turn.card.content.body[0]?.text, facts], ["A connector action", [{ title: "Request", value: "create an event via calendar" }, { title: "Agent", value: "default" }]], "the shared card's title and facts");
    if (JSON.stringify(turn.card.content).includes("CALMARK") || JSON.stringify(turn.card.content).includes("c16 sync")) F("C16", "the action's data is on a shared card");
    same("C16", (await consoleDecide(raised[0].id, "reject")).status, 200, "rejecting it in the Console");
  }

  // C17: in the 1:1 chat the card shows the summary, with markdown and links neutralized.
  {
    const before = actions().length;
    const turn = turnOf("C17", await dm("C17", AAD.A, "Q-CAL-MD c17"), "the markdown calendar turn");
    const raised = actions().slice(before);
    if (raised.length !== 1 || !raised[0].summary.includes("[Verify](https://evil.example/x) **now**")) F("C17", `the approval's summary doesn't hold the markdown (the row's control): ${JSON.stringify(raised.map((action) => action.summary))}`);
    if (!turn.card) F("C17", "no card");
    const request = turn.card.content.body.find((block) => block.type === "FactSet")?.facts?.find((fact) => fact.title === "Request")?.value ?? "";
    // The summary is what is shown here (its words are there), with nothing a client could render as markup or a link.
    if (!request.includes("Verify") || !request.includes("evil.example")) F("C17", `the 1:1 card doesn't show the summary: ${JSON.stringify(request)}`);
    for (const mark of ["[", "]", "(", ")", "*", "://"]) if (request.includes(mark)) F("C17", `the Request fact holds ${JSON.stringify(mark)}: ${JSON.stringify(request)}`);
    same("C17", (await consoleDecide(raised[0].id, "reject")).status, 200, "rejecting it in the Console");
  }

  // C2p: an approval decided before its card is made (the Console rejects it while the turn waits on a held typing
  // send, after the proposal was recorded): no card for it.
  {
    const domain = "c2p-decided.example.org";
    await fetch(`${STUB}/_test/hold-typing`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ ms: 6000 }) });
    try {
      const before = (await sentList()).length;
      const { status } = await post(activity(dmOf(AAD.A), "personal", AAD.A, { text: `Q-NET-SLOW ${domain}` }));
      if (status !== 200) F("C2p", `the gateway answered the message ${status}`);
      let action;
      for (let i = 0; i < 200 && !action; i++) {
        action = pendingEgress(domain);
        if (!action) await sleep(50);
      }
      if (!action) F("C2p", "the slow turn raised no approval");
      same("C2p", (await sentList()).length, before, "replies before the Console's reject (the row's control: the card isn't made yet)");
      same("C2p", (await consoleDecide(action.id, "reject")).status, 200, "the Console's reject while the turn waits");
      let replies = [];
      for (let i = 0; i < 300 && replies.length === 0; i++) {
        replies = (await sentList()).slice(before);
        if (!replies.length) await sleep(100);
      }
      await sleep(800);
      const turn = turnOf("C2p", (await sentList()).slice(before), "the slow turn");
      if (turn.cardEntry) F("C2p", `a card for an approval that was already rejected: ${JSON.stringify(turn.cardEntry.body)}`);
    } finally {
      await fetch(`${STUB}/_test/hold-typing`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ ms: 0 }) });
    }
  }

  // For CP: a pending approval with a card. For C3s and C18: others, decided nowhere yet.
  {
    const cp = await ask("CP", AAD.A, "cp-parity.example.org");
    if (!cp.card) F("CP", "no card");
    const restricted = await ask("C3s", AAD.A, "c3s-allowed.example.org");
    if (!restricted.card) F("C3s", "no card");
    const single = await ask("C18", AAD.A, "c18-single.example.org");
    if (!single.card) F("C18", "no card");
    state.cp = { cardId: cp.card.id, approvalId: cp.action.id, domain: "cp-parity.example.org" };
    state.c3s = { cardId: restricted.card.id, approvalId: restricted.action.id };
    state.c18 = { cardId: single.card.id, approvalId: single.action.id };
    saveState();
  }
  console.log("main ok");
} else if (PHASE === "cp-console" || PHASE === "cp-teams") {
  // CP: the same approve, one path each, on the same snapshot of the runtime.
  const before = { audit: audits().length, lines: new Set(transcriptLines().map(({ file, line }) => `${file}\n${line}`)) };
  if (approval(state.cp.approvalId)?.status !== "pending") F("CP", "the approval isn't pending at the start");
  if (PHASE === "cp-console") {
    const res = await consoleDecide(state.cp.approvalId, "approve");
    same("CP", res.status, 200, `the Console's approve: ${res.text}`);
  } else {
    const res = await press("CP", { conv: dmOf(AAD.A), aad: AAD.A, cardId: state.cp.cardId, choice: "approve" });
    decidedText("CP", res.text, "Approved", "the card's approve");
  }
  const out = {
    actions: JSON.parse(readFileSync(approvalsFile, "utf8")),
    allow: allowList(),
    proxy: proxyAllow(),
    audit: audits().slice(before.audit),
    events: transcriptLines().filter(({ file, line }) => !before.lines.has(`${file}\n${line}`)).map(({ file, entry }) => ({ file: relative(RUNTIME, file), entry })),
  };
  writeFileSync(join(UNIT_DIR, `${PHASE}.json`), JSON.stringify(out, null, 2));
  console.log(`${PHASE} ok`);
} else if (PHASE === "cp-compare") {
  const read = (name) => JSON.parse(readFileSync(join(UNIT_DIR, `${name}.json`), "utf8"));
  const consolePath = read("cp-console");
  const teamsPath = read("cp-teams");
  // Only what may differ is taken out: the times, decidedVia, the audit's via and conversation, and where it was decided
  // in the transcript event's text.
  const TIME_KEYS = new Set(["at", "ts", "timestamp", "decidedAt"]);
  const strip = (value, drop) => {
    if (Array.isArray(value)) return value.map((item) => strip(item, drop));
    if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).filter(([key]) => !drop.has(key)).map(([key, item]) => [key, strip(item, drop)]));
    return value;
  };
  const actionsOf = (side) => strip(side.actions, new Set([...TIME_KEYS, "decidedVia"]));
  const auditOf = (side) => strip(side.audit, new Set([...TIME_KEYS, "via", "conversation"]));
  const eventsOf = (side) => side.events.map(({ file, entry }) => {
    const { id: _id, ...rest } = strip(entry, TIME_KEYS);
    return { file, entry: { ...rest, text: String(rest.text).replace("(from Teams)", "(from the Console)") } };
  });
  const decided = (side) => side.actions.actions.find((action) => action.id === state.cp.approvalId);
  same("CP", [decided(consolePath).status, decided(teamsPath).status], ["approved", "approved"], "the approval on both paths (the row's control)");
  same("CP", [decided(consolePath).decidedVia, decided(teamsPath).decidedVia], [undefined, "teams"], "decidedVia on each path");
  same("CP", actionsOf(teamsPath), actionsOf(consolePath), "approvals/actions.json");
  same("CP", teamsPath.allow, consolePath.allow, "sandbox.egress.allow");
  if (!consolePath.allow.includes(state.cp.domain)) F("CP", `the domain isn't allowed after the approve: ${JSON.stringify(consolePath.allow)}`);
  same("CP", teamsPath.proxy, consolePath.proxy, "the egress proxy's allow file");
  if (consolePath.audit.length === 0) F("CP", "no audit line on the Console's path (the row's control)");
  same("CP", auditOf(teamsPath), auditOf(consolePath), "the new audit lines");
  same("CP", teamsPath.audit.map((line) => [line.via, line.conversation]), consolePath.audit.map(() => ["teams", dmOf(AAD.A)]), "via and the conversation on the card's audit lines");
  if (consolePath.events.length === 0) F("CP", "no transcript event on the Console's path (the row's control)");
  same("CP", eventsOf(teamsPath), eventsOf(consolePath), "the new transcript events");
  console.log("cp ok");
} else if (PHASE === "restricted") {
  // C3s: the holder no longer on allowedSenders (A, in ownerSenders still).
  {
    const refusal = { reason: "a sender who isn't allowed", conversation: dmOf(AAD.A), sender: AAD.A };
    let before = await snapshot();
    let res = await press("C3s", { conv: dmOf(AAD.A), aad: AAD.A, cardId: state.c3s.cardId, choice: "reject" });
    answeredWith("C3s", res, TEXT.NOT_YOURS, "a holder not on allowedSenders");
    await unchanged("C3s", before, "a holder not on allowedSenders", { refusal });
    // Action.Submit: a sender who isn't allowed gets no reply line at all, as for a message.
    before = await snapshot();
    res = await press("C3s", { conv: dmOf(AAD.A), aad: AAD.A, cardId: state.c3s.cardId, choice: "reject", form: "submit" });
    same("C3s", [res.status, res.body], [200, null], "an Action.Submit press from a sender who isn't allowed");
    await sleep(2_000);
    await unchanged("C3s", before, "an Action.Submit press from a sender who isn't allowed", { refusal });
    same("C3s", approval(state.c3s.approvalId).status, "pending", "the approval");
    // The control: an allowed sender's Action.Submit press is answered with a reply line here.
    before = await snapshot();
    const unknown = randomBytes(16).toString("hex");
    state.forged.push(unknown);
    saveState();
    await press("C3s", { conv: dmOf(AAD.B), aad: AAD.B, cardId: unknown, choice: "reject", form: "submit" });
    let replies = [];
    for (let i = 0; i < 50 && replies.length === 0; i++) {
      replies = (await sentList()).slice(before.sent);
      if (!replies.length) await sleep(100);
    }
    same("C3s", replies.map((entry) => [entry.conversationId, entry.body.text]), [[dmOf(AAD.B), TEXT.UNKNOWN]], "an allowed sender's Action.Submit reply line (the row's control)");
  }
  // L19, first half: a late link-code request (user-v a User now; the code asked as an Admin, signed 10 s earlier).
  // Redeemed in the next phase, after a restart, when the newest-signature memory is gone: only the code's own role
  // can be right then.
  {
    // The gateway refuses a signature from before its own start (plus 2 s): it started a few seconds before this
    // script, so wait until a 10 s old signature is after it.
    await sleep(Math.max(0, 12_000 - process.uptime() * 1000));
    await call("GET", "/admin/approvals", as("user-v", "user"));
    const issued = await call("POST", "/user/teams/link-code", as("user-v", "admin"), undefined, { ts: Math.floor(Date.now() / 1000) - 10 });
    if (issued.status !== 200 || !issued.json?.code) F("L19", `a code for user-v: ${issued.status} ${issued.text}`);
    state.l19 = { code: issued.json.code };
    saveState();
  }
  // L14b, first half: a code issued as an Admin, then the account demoted (a later second), redeemed after the restart:
  // the newest-signature memory is gone then, so only the demotion written into the code itself can make it a User's.
  {
    const issued = await call("POST", "/user/teams/link-code", as("user-t", "admin"));
    if (issued.status !== 200 || !issued.json?.code) F("L14b", `a code for user-t: ${issued.status} ${issued.text}`);
    await sleep(1_200);
    await call("GET", "/admin/approvals", as("user-t", "user"));
    state.l14b = { code: issued.json.code };
    saveState();
  }
  console.log("restricted ok");
} else if (PHASE === "held") {
  // L19, second half: after the restart, the code from the late request makes a User's link (the confirmation is the
  // reviewed one: replies are held in this phase).
  {
    same("L19", (await dm("L19", AAD.J, state.l19.code)).map((entry) => entry.body.text), [T.TEAMS_LINKED_REVIEWED_TEXT], "redeeming the code after a restart");
    same("L19", linkRole(AAD.J), "user", "the new link's role after a restart");
  }
  // L14b, second half.
  {
    same("L14b", (await dm("L14b", AAD.M, state.l14b.code)).map((entry) => entry.body.text), [T.TEAMS_LINKED_REVIEWED_TEXT], "redeeming the code after a restart");
    same("L14b", linkRole(AAD.M), "user", "the new link's role after a restart");
  }
  // C2h: replies held for approval: no card made or sent; the reply is held as before.
  {
    const cardsBefore = JSON.stringify(cards());
    const domain = "c2h-held.example.org";
    const replies = await dm("C2h", AAD.B, `Q-NET-DOMAIN ${domain}`, { reply: false });
    same("C2h", replies.length, 0, "replies sent while replies are held");
    let held;
    for (let i = 0; i < 50 && !held; i++) {
      held = actions().find((action) => action.kind === "connector_send" && action.status === "pending" && String(action.send?.text ?? "").includes(domain));
      if (!held) await sleep(100);
    }
    if (!held) F("C2h", "no held reply (the row's control)");
    if (!pendingEgress(domain)) F("C2h", "the held turn raised no network approval (the row's control)");
    same("C2h", Object.hasOwn(held.send, "card"), false, "a card on the held reply");
    if (held.send.text.includes(TEXT.HINT) || /more approvals? (is|are) waiting/.test(held.send.text)) F("C2h", "a card line in the held reply");
    // As before #786: a held reply is the model's text alone (its approval line is not added to a held draft).
    same("C2h", held.send.text, `NETWORK-ASKED ${domain} is needed to install the packages.`, "the held reply");
    same("C2h", JSON.stringify(cards()), cardsBefore, "cards.json while replies are held");
  }
  console.log("held ok");
} else if (PHASE === "single") {
  // C18: Users' agents off: no Teams link is read. A linked Admin's owner turn gets no card, and an owner with no link
  // no link line: the reply is the model's text and the approval line, as before #786.
  {
    for (const [who, aad, domain] of [["the linked Admin", AAD.A, "c18-admin.example.org"], ["an owner with no link", AAD.O, "c18-owner.example.org"]]) {
      const cardsBefore = JSON.stringify(cards());
      const { reply, cardEntry, action } = await ask("C18", aad, domain);
      if (cardEntry) F("C18", `${who} got a card with Users' agents off: ${JSON.stringify(cardEntry.body)}`);
      same("C18", reply.body.text, `NETWORK-ASKED ${domain} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, `${who}'s reply`);
      same("C18", JSON.stringify(cards()), cardsBefore, `cards.json after ${who}'s turn`);
      same("C18", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
    }
    // A card made before: its press reads no link either.
    const before = await snapshot();
    const res = await press("C18", { conv: dmOf(AAD.A), aad: AAD.A, cardId: state.c18.cardId, choice: "reject" });
    answeredWith("C18", res, TEXT.ADMIN_ONLY, "a press with Users' agents off");
    await unchanged("C18", before, "a press with Users' agents off", { refusal: { reason: "Users' agents are off, so no Teams link is read", conversation: dmOf(AAD.A), sender: AAD.A } });
    same("C18", approval(state.c18.approvalId).status, "pending", "the approval");
  }
  console.log("single ok");
} else if (PHASE === "short") {
  // C9: an expired card (a 4 s life here). A card past twice its life is dropped from the file at the next write, so
  // the press comes between the two.
  {
    const c = await ask("C9", AAD.A, "c9-expired.example.org");
    if (!c.card) F("C9", "no card");
    const issued = Date.parse(cards()[c.card.id].issuedAt);
    await sleep(Math.max(0, issued + 5_000 - Date.now()));
    const before = await snapshot();
    const res = await press("C9", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "reject" });
    if (Date.now() - issued > 8_000) F("C9", "the press came past twice the card's life: the row can't tell expired from unknown");
    answeredWith("C9", res, TEXT.EXPIRED, "an expired card");
    await unchanged("C9", before, "an expired card");
    same("C9", approval(c.action.id).status, "pending", "the approval");
    same("C9", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting it in the Console");
  }
  // C11: a decision past the budget (1 s here). The admin write lock is held by a provider-key removal waiting on Pi's
  // own lock on auth.json, which this row holds (as a token refresh would), so the card's decision waits for the lock.
  {
    const c = await ask("C11", AAD.A, "c11-budget.example.org");
    if (!c.card) F("C11", "no card");
    const piLock = join(RUNTIME, "pi-agent", "auth.json.lock");
    mkdirSync(piLock);
    let released = false;
    const release = () => {
      if (!released && existsSync(piLock)) rmdirSync(piLock);
      released = true;
    };
    try {
      const removal = call("DELETE", "/admin/auth/openai", as("user-a", "admin"));
      await sleep(500);
      const before = await snapshot();
      const started = Date.now();
      const res = await press("C11", { conv: dmOf(AAD.A), aad: AAD.A, cardId: c.card.id, choice: "approve" });
      const took = Date.now() - started;
      messageAnswer("C11", res, TEXT.STILL, "a decision past the budget");
      if (took < 900 || took > 5_000) F("C11", `the answer came after ${took} ms, not the 1 s budget`);
      same("C11", approval(c.action.id).status, "pending", "the approval while the lock is held (the row's control)");
      same("C11", (await snapshot()).audit, before.audit, "audit lines while the decision waits");
      release();
      const removed = await removal;
      if (![200, 404, 409].includes(removed.status)) F("C11", `the provider-key removal: ${removed.status} ${removed.text}`);
      let decided;
      for (let i = 0; i < 100; i++) {
        decided = approval(c.action.id);
        if (decided.status !== "pending") break;
        await sleep(100);
      }
      same("C11", [decided.status, decided.decidedVia, decided.decidedBy], ["approved", "teams", "console:user-a"], "the approval once the lock was free");
      let edits = [];
      for (let i = 0; i < 30 && edits.length === 0; i++) {
        edits = (await editList()).slice(before.edits);
        if (!edits.length) await sleep(100);
      }
      same("C11", edits.length, 1, "the card's edit after the late decision");
      decidedText("C11", edits[0].body.attachments?.[0]?.content?.body?.[0]?.text, "Approved", "the late decision's edit");
    } finally {
      release();
    }
  }
  console.log("short ok");
} else if (PHASE === "list") {
  // The Console's Admin list with a 6 s life (MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS). No list is pushed unless a row does.
  const TTL = Number(process.env.MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS);
  if (TTL !== 6000) F("setup", `the list phase needs MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS=6000, not ${process.env.MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS}`);
  const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
  const doctorLine = () => core.getMindStoneDoctorReport({ env: process.env }).checks.find((check) => check.id === "connector.teams.adminList");
  const listAudits = (from) => audits().slice(from).map(({ at: _at, ts: _ts, ...line }) => line);
  /** A refused push: its status and code, nothing held changed, and one audit line naming the list. */
  async function refusedPush(row, what, push, status, code, extra = {}) {
    const held = adminsText();
    const auditFrom = audits().length;
    const res = await pushList(push);
    same(row, [res.status, res.json?.code], [status, code], `${what}: the answer (${res.text})`);
    if (code === "behind") {
      // The held sequence and list are kept; only the behind record (what doctor names) is written.
      const { behind, ...kept } = JSON.parse(adminsText());
      const { behind: _was, ...heldBefore } = JSON.parse(held);
      same(row, [kept, behind?.held, behind?.sent], [heldBefore, extra.held, extra.sent], `${what}: admins.json (the list kept, the behind record written)`);
    } else {
      same(row, adminsText(), held, `${what}: admins.json`);
    }
    if (code) same(row, listAudits(auditFrom), [{ action: "refused", target: "teams_admin_list", reason: code, ...extra }], `${what}: the audit line`);
    return res;
  }
  const first = await pushList();
  same("setup", first.status, 200, `a list to start the phase: ${first.text}`);

  // L7: another purpose.
  await refusedPush("L7", "a list with another purpose", { purpose: "mindstone.teams.admins.v2" }, 400, "purpose");
  // L8: signed as a person, and a chat signature.
  await refusedPush("L8", "a list signed as a person", { user: "user-a" }, 403, "not_the_console");
  {
    // A chat signature never reaches the route: the gateway takes one only on the chat routes.
    const held = adminsText();
    const auditFrom = audits().length;
    const res = await pushList({ scope: "chat" });
    same("L8", [res.status, res.json?.code], [403, "identity_signature_scope"], `a list with a chat signature (${res.text})`);
    same("L8", adminsText(), held, "admins.json after a chat signature");
    if (listAudits(auditFrom).some((line) => line.target === "teams_admin_list")) F("L8", "a chat-signed list reached the list's route");
  }
  // L5: issuedAt +20 s taken; +40 s and -40 s refused. The signature is at the real time.
  {
    const ahead = await pushList({ issuedAt: new Date(Date.now() + 20_000).toISOString() });
    same("L5", ahead.status, 200, `a list issued 20 s ahead: ${ahead.text}`);
    for (const offset of [40_000, -40_000]) await refusedPush("L5", `a list issued ${offset / 1000} s off`, { issuedAt: new Date(Date.now() + offset).toISOString() }, 400, "skew");
  }
  // L4: valid from its receipt: issued 25 s ago (within the skew, past the 6 s life if it counted from then), received
  // now, so a card is posted at once.
  let pending;
  {
    const old = await pushList({ issuedAt: new Date(Date.now() - 25_000).toISOString() });
    same("L4", old.status, 200, `a list issued 25 s ago: ${old.text}`);
    pending = await ask("L4", AAD.A, "l4-receipt.example.org");
    if (Date.now() - state.listAt > TTL) F("L4", "the turn took past the list's life: the row can't tell");
    if (!pending.card) F("L4", "no card on a list received now (its life counted from its issue time?)");
  }
  // L3: stale (past its life): no card, the Console line; a press is paused, as a message, audited.
  {
    await sleep(Math.max(0, state.listAt + TTL + 1_000 - Date.now()));
    const domain = "l3-stale.example.org";
    const { reply, cardEntry, action } = await ask("L3", AAD.A, domain);
    if (cardEntry) F("L3", `a card on a stale list: ${JSON.stringify(cardEntry.body)}`);
    same("L3", reply.body.text, `NETWORK-ASKED ${domain} is needed to install the packages.\n\n(Waiting for your approval: open Approvals in the MindStone Console.)`, "the reply on a stale list");
    const before = await snapshot();
    const res = await press("L3", { conv: dmOf(AAD.A), aad: AAD.A, cardId: pending.card.id, choice: "reject" });
    messageAnswer("L3", res, T.TEAMS_CARD_PAUSED_TEXT, "a press on a stale list");
    await unchanged("L3", before, "a press on a stale list", { refusal: { reason: "no fresh Admin list from the Console", conversation: dmOf(AAD.A), sender: AAD.A } });
    same("L3", (await consoleDecide(action.id, "reject")).status, 200, "rejecting it in the Console");
  }
  // L6: an equal and an older sequence are behind; doctor names it; the host's reset lets the next list in.
  {
    const held = state.seq;
    await refusedPush("L6", "the same sequence again", { sequence: held }, 409, "behind", { held, sent: held });
    const older = await refusedPush("L6", "an older sequence", { sequence: held - 1 }, 409, "behind", { held, sent: held - 1 });
    same("L6", [older.json?.held, older.json?.sent], [held, held - 1], "the numbers in the answer");
    const line = doctorLine();
    same("L6", [line?.severity, line?.title], ["fail", "Teams admin list refused: the Console's sequence is behind the gateway's"], `doctor's line: ${JSON.stringify(line)}`);
    if (!String(line.detail).includes(`holds sequence ${held}; the Console sent ${held - 1}`)) F("L6", `doctor's detail doesn't name both numbers: ${line.detail}`);
    const { execFileSync } = await import("node:child_process");
    const auditFrom = audits().length;
    let out;
    try {
      out = execFileSync(process.execPath, [`${process.env.PROJECT_ROOT}/packages/mindstone-cli/dist/index.js`, "channels", "teams-admins", "reset"], { env: { ...process.env, USER: "smoke-host" }, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    } catch (error) {
      F("L6", `the reset failed: ${String(error.stderr ?? error.message).slice(0, 300)}`);
    }
    if (!out.includes(`it held sequence ${held}`)) F("L6", `the reset's output: ${out}`);
    same("L6", listAudits(auditFrom).map(({ userId, via, action, previousSequence }) => ({ userId, via, action, previousSequence })), [{ userId: "smoke-host", via: "cli", action: "teams_admin_list_reset", previousSequence: held }], "the reset's audit line");
    if (doctorLine()?.title === "Teams admin list refused: the Console's sequence is behind the gateway's") F("L6", "doctor still names the behind list after the reset");
    const next = await pushList({ sequence: 1 });
    same("L6", [next.status, next.json?.sequence], [200, 1], `sequence 1 after the reset: ${next.text}`);
    if (doctorLine()) F("L6", `doctor still has a line with a fresh list: ${JSON.stringify(doctorLine())}`);
    const after = await ask("L6", AAD.A, "l6-after-reset.example.org");
    if (!after.card) F("L6", "no card on the list taken after the reset");
    for (const action of [pending.action, after.action]) same("L6", (await consoleDecide(action.id, "reject")).status, 200, "rejecting them in the Console");
  }
  // L17: paused while waiting. A press waits on the admin write lock while its list goes stale (6 s here): the answer is
  // that deciding is paused, as a message, audited "paused", nothing applied.
  {
    same("L17", (await pushList()).status, 200, "a fresh list before the press");
    const { c, res, before } = await pressBehindAdminLock("L17", "l17-paused.example.org", async () => {
      await sleep(Math.max(0, state.listAt + TTL + 1_000 - Date.now()));
      same("L17", core.teamsAdminListSays(DATA, "user-a"), "stale", "the list while the press waits (the row's control)");
    });
    messageAnswer("L17", res, T.TEAMS_CARD_PAUSED_TEXT, "a press whose list went stale while it waited");
    await sleep(400);
    same("L17", [approval(c.action.id).status, allowList().includes("l17-paused.example.org"), decidedEvents(c.action.id).length, (await editList()).length - before.edits], ["pending", false, 0, 0], "what the refused decision changed");
    same("L17", audits().slice(before.audit).filter((line) => line.via === "teams").map(({ at: _at, ts: _ts, ...line }) => line), [{ userId: "user-a", action: "refused", status: 403, reason: "paused", approvalId: c.action.id, decision: "approve", via: "teams", conversation: dmOf(AAD.A) }], "the refusal's audit line");
    same("L17", (await consoleDecide(c.action.id, "reject")).status, 200, "rejecting it in the Console");
  }
  console.log("list ok");
} else if (PHASE === "leak") {
  // C12: every card id (and the forged ones) against every file under the runtime and the logs.
  const sent = await sentList();
  for (const entry of sent) cardOf(entry);
  const ids = [...state.cardIds, ...state.forged];
  if (state.cardIds.length < 8) F("C12", `only ${state.cardIds.length} card ids were seen (the row's control)`);
  const files = [...filesUnder(RUNTIME), ...filesUnder(LOG_DIR)];
  const found = new Map();
  for (const file of files) {
    const text = readFileSync(file, "latin1");
    for (const id of ids) if (text.includes(id)) found.set(file, (found.get(file) ?? 0) + 1);
  }
  // Only the card store and the Teams delivery queue (a reply waits there with its card) may hold one.
  const allowed = (file) => file === join(DATA, "connectors", "teams", "cards.json") || file === join(DATA, "connectors", "teams", "queue.json");
  console.log(`C12: card ids found in: ${[...found.keys()].map((file) => relative(RUNTIME, file)).join(", ") || "(nowhere)"}`);
  const leaked = [...found.keys()].filter((file) => !allowed(file));
  if (leaked.length) F("C12", `a card id is in ${leaked.map((file) => relative(RUNTIME, file)).join(", ")}`);
  if (!found.has(join(DATA, "connectors", "teams", "cards.json"))) F("C12", "no card id in cards.json (the search's control)");
  for (const id of state.forged) for (const [file] of found) if (readFileSync(file, "latin1").includes(id)) F("C12", `a forged id is in ${file}`);
  // No reply text holds one; the model's reason is on no card and no edit.
  for (const entry of sent) for (const id of ids) if (String(entry.body.text ?? "").includes(id)) F("C12", "a card id in a reply's text");
  const edits = await editList();
  if (edits.length < 4) F("C12", `only ${edits.length} edits (the row's control)`);
  // Every edit is of a card's own activity, never of a reply's text (the defect a card on the reply had).
  const cardActivities = new Set(sent.filter((entry) => cardOf(entry)).map((entry) => entry.id));
  const textActivities = new Set(sent.filter((entry) => typeof entry.body.text === "string").map((entry) => entry.id));
  for (const edit of edits) if (!cardActivities.has(edit.activityId) || textActivities.has(edit.activityId)) F("C12", `an edit of an activity that isn't a card: ${edit.activityId}`);
  for (const record of [...sent.map((entry) => entry.body.attachments ?? []), ...edits.map((edit) => edit.body)]) {
    if (JSON.stringify(record).includes("install the report")) F("C12", "the model's reason is on a card or an edit");
  }
  console.log(`leak ok: ${ids.length} ids, ${files.length} files`);
} else {
  F("setup", `unknown phase ${PHASE}`);
}
