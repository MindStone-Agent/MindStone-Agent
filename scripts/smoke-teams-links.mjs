// The test half of scripts/smoke-teams-links.sh (#491): run by it, with the gateway, the Teams stub and the model stub
// already up. `node scripts/smoke-teams-links.mjs links` runs TL0 to TL9, TL11, TL14, TL15, TR0 to TR8, TR10,
// TR12 and TA1 to TA21 but TA9; `reset` runs TR9 and TR11 (classification on, a new gateway process); `approval`
// runs TA9, TL12 and TL16; `off` runs TL13. Exits 1 at the first failed row, naming it.
import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { execFileSync } from "node:child_process";

const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const gw = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const api = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/user-api.js`);

const PHASE = process.argv[2];
const { BASE, TEAMS_STUB_URL: STUB, DATA, LOG_DIR, UNIT_DIR } = process.env;
const TENANT = process.env.TEAMS_SMOKE_TENANT_ID;
const BOT_ID = `28:${process.env.TEAMS_SMOKE_APP_ID}`;
const SERVICE_URL = `${STUB}/teams/`;
const { privateKey } = JSON.parse(process.env.TL_IDENTITY_KEYS);
const AAD = {
  X: "0a0a0a0a-0000-4000-8000-00000000000a",
  Y: "0b0b0b0b-0000-4000-8000-00000000000b",
  Z: "0c0c0c0c-0000-4000-8000-00000000000c",
  W: "0d0d0d0d-0000-4000-8000-00000000000d",
  V: "0e0e0e0e-0000-4000-8000-00000000000e",
  A: "0f0f0f0f-0000-4000-8000-00000000000f",
  U: "01010101-0000-4000-8000-000000000001", // not on allowedSenders
};
const CODES_FILE = join(UNIT_DIR, "codes.json");
const codes = existsSync(CODES_FILE) ? JSON.parse(readFileSync(CODES_FILE, "utf8")) : [];

const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  process.exit(1);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const answered = (row, replies, what) => {
  if (replies.length !== 1 || !String(replies[0]).startsWith("CHAT-REPLY-OK")) F(row, `${what}: got ${JSON.stringify(replies)}, want one model reply`);
};
const same = (row, got, want, what) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) F(row, `${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};

// --- The Console's side: signed requests to /user and /admin ---
const sign = (method, target, bodyText, headers) => {
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, scope: "request", method, target, body: bodyText ?? null }) };
};
const as = (user, role = "user") => ({ "x-mindstone-admin-token": process.env.TL_ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
async function call(method, path, headers, body, { signed = true } = {}) {
  const text = body === undefined ? undefined : JSON.stringify(body);
  const base = { authorization: `Bearer ${process.env.TL_GATEWAY_TOKEN}`, "content-type": "application/json", ...headers };
  const res = await fetch(BASE + path, { method, headers: signed ? sign(method, path, text, base) : base, ...(text === undefined ? {} : { body: text }) });
  const out = await res.text();
  let json;
  try {
    json = JSON.parse(out);
  } catch {}
  return { status: res.status, text: out, json, headers: res.headers };
}
async function issue(user, role = "user") {
  const res = await call("POST", "/user/teams/link-code", as(user, role));
  if (res.status === 200 && res.json?.code) {
    codes.push(res.json.code);
    writeFileSync(CODES_FILE, JSON.stringify(codes));
  }
  return res;
}
async function code(row, user, role) {
  const res = await issue(user, role);
  if (res.status !== 200) F(row, `a code for ${user}: ${res.status} ${res.text}`);
  return res.json.code;
}
const linkOf = async (user, role) => {
  const res = await call("GET", "/user/teams/link", as(user, role));
  if (res.status !== 200) F("link state", `GET /user/teams/link for ${user}: ${res.status} ${res.text}`);
  return res.json;
};
const adminLinks = async () => (await call("GET", "/admin/teams/links", as("user-a", "admin"))).json?.links ?? [];

// --- The Teams side: activities the stub signs and posts, and the replies it receives ---
const sentList = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
function activity(conv, type, text, aad, extra = {}) {
  return {
    type: "message",
    id: `act-${randomUUID()}`,
    timestamp: new Date().toISOString(),
    serviceUrl: SERVICE_URL,
    channelId: "msteams",
    from: { id: `29:${aad.slice(0, 8)}`, name: "Smoke sender", aadObjectId: aad },
    recipient: { id: BOT_ID, name: "MindStone" },
    conversation: { id: conv, conversationType: type, tenantId: TENANT },
    channelData: { tenant: { id: TENANT } },
    text,
    ...extra,
  };
}
const dmOf = (aad) => `a:dm-${aad.slice(0, 8)}`;
const GROUP = "19:group-smoke@thread.v2";
/** Sends one activity and returns the reply texts that came back (none within 2.5 s when no reply is expected). */
async function teams(row, act, { reply = true } = {}) {
  const before = (await sentList()).length;
  const res = await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${BASE}/api/messages`, activity: act, jwt: {} }) });
  const { status } = await res.json();
  if (status !== 200) F(row, `the gateway answered the activity ${status}`);
  const until = Date.now() + (reply ? 30_000 : 2_500);
  while (Date.now() < until) {
    const sent = await sentList();
    if (reply && sent.length > before) {
      await sleep(300); // a second reply would be a defect: give it the chance to show
      return (await sentList()).slice(before).map((entry) => entry.body.text);
    }
    await sleep(100);
  }
  return (await sentList()).slice(before).map((entry) => entry.body.text);
}
const dm = (row, aad, text, options) => teams(row, activity(dmOf(aad), "personal", text, aad), options);
const mention = { entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT_ID, name: "MindStone" } }] };
const group = (row, aad, text, mentioned, options) => teams(row, activity(GROUP, "groupChat", mentioned ? `<at>MindStone</at> ${text}` : text, aad, mentioned ? mention : {}), options);

// --- What was stored, and what the model was asked ---
const modelRecords = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((record) => record.role === "chat");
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
const holding = (files, needle) => files.filter((file) => readFileSync(file).includes(needle));
const userStore = (id) => join(DATA, "agents", id);
const installFiles = () => filesUnder(DATA, (path) => path === join(DATA, "agents"));
const storedIn = (needle) => ({
  install: holding(installFiles(), needle).length > 0,
  x1: holding(filesUnder(userStore("ua-x1")), needle).length > 0,
  x2: holding(filesUnder(userStore("ua-x2")), needle).length > 0,
  x3: holding(filesUnder(userStore("ua-x3")), needle).length > 0,
  y1: holding(filesUnder(userStore("ua-y1")), needle).length > 0,
});
const nowhere = { install: false, x1: false, x2: false, x3: false, y1: false };
const linksFile = () => JSON.parse(readFileSync(join(DATA, "connectors", "teams", "links.json"), "utf8"));
const audits = () => {
  const dir = join(DATA, "admin");
  const lines = [];
  for (const file of filesUnder(dir)) lines.push(...readFileSync(file, "utf8").split("\n").filter(Boolean));
  return lines;
};

const T = gw;
const LINKED = T.TEAMS_LINKED_TEXT;
const INVALID = T.TEAMS_LINK_INVALID_TEXT;
const RATE = T.TEAMS_LINK_RATE_LIMITED_TEXT;
const GROUP_LINE = T.TEAMS_LINK_GROUP_TEXT;
const UNAVAILABLE = T.TEAMS_AGENT_UNAVAILABLE_TEXT;
for (const [name, value] of Object.entries({ LINKED, INVALID, RATE, GROUP_LINE, UNAVAILABLE })) if (typeof value !== "string") F("setup", `${name} isn't exported`);

if (PHASE === "links") {
  // TR0 (control): before any link, a 1:1 message goes to the connector's agent.
  {
    const replies = await dm("TR0", AAD.X, "TR0-MARK hello");
    same("TR0", replies.length, 1, "replies to an unlinked sender");
    // Four words of four letters, and one of sixteen, are ordinary text: answered by the model, never taken for a code.
    answered("TR0", await dm("TR0", AAD.X, "what does this mean"), "four four-letter words in a 1:1 chat");
    answered("TR0", await dm("TR0", AAD.X, "internationalize"), "a sixteen-letter word in a 1:1 chat");
    answered("TR0", await group("TR0", AAD.X, "what does this mean", true), "four four-letter words in a group chat");
    same("TR0", storedIn("TR0-MARK"), { ...nowhere, install: true }, "where the unlinked message was stored");
  }

  // TL0: the link state and the choices, before linking.
  {
    const x = await linkOf("user-x");
    same("TL0", x.repliesReviewed, false, "repliesReviewed with replies sent as they are");
    same("TL0", x.levelReset, null, "levelReset with no Teams conversation and classification off");
    same("TL0", [x.linked, x.agentId, x.defaultAgentId, x.choices.map((c) => c.id), x.chats], [false, null, "ua-x1", ["ua-x1", "ua-x2", "ua-x3"], "direct"], "user-x's link state");
    const a = await linkOf("user-a", "admin");
    same("TL0", [a.linked, a.defaultAgentId, a.choices], [false, null, [{ id: null, name: "The install's agent" }, { id: "ua-a1", name: "Admin one" }]], "an Admin's link state");
  }

  // TL1: link.
  const cx = await code("TL1", "user-x");
  {
    if (!/^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}$/.test(cx)) F("TL1", `the code isn't four groups of four base32 characters: ${cx}`);
    const issued = await issue("user-x"); // a second code replaces the first: one live code per account
    if (issued.status !== 200) F("TL1", `a second code: ${issued.status}`);
    if (issued.headers.get("cache-control") !== "no-store") F("TL1", `the code was sent without Cache-Control: no-store (${issued.headers.get("cache-control")})`);
    const ttl = Date.parse(issued.json.expiresAt) - Date.now();
    if (ttl < 9 * 60_000 || ttl > 10 * 60_000 + 5_000) F("TL1", `the code lasts ${ttl} ms, not 10 minutes`);
    same("TL1", await dm("TL1", AAD.X, cx), [INVALID], "the first code after a second was issued");
    const chats = modelRecords().length;
    // In lower case: the same code.
    same("TL1", await dm("TL1", AAD.X, ` ${issued.json.code.toLowerCase()} `), [LINKED], "the reply to a live code in a 1:1 chat");
    same("TL1", modelRecords().length, chats, "model calls for a link code");
    const x = await linkOf("user-x");
    same("TL1", [x.linked, x.source, x.linkedAs], [true, "code", "Smoke sender"], "user-x's link after the code");
    same("TL1", (await adminLinks()).map((l) => [l.userId, l.senderAadObjectId]), [["user-x", AAD.X]], "the Admin's list");
    if (!audits().some((line) => line.includes('"teams_linked"') && line.includes('"user-x"') && line.includes(`"sender":"${AAD.X}"`))) F("TL1", "no teams_linked audit line naming the sender");
    // The link code message is stored nowhere (TL9 checks every code against every file).
  }
  const usedByX = codes[codes.length - 1];

  // TL2: reused, and from another sender.
  {
    same("TL2", await dm("TL2", AAD.X, usedByX), [INVALID], "a reused code");
    same("TL2", await dm("TL2", AAD.Z, usedByX), [INVALID], "a used code from another sender");
    same("TL2", (await adminLinks()).map((l) => l.senderAadObjectId), [AAD.X], "links after a used code from another sender");
  }

  // TR1: a linked sender's 1:1 message, on the User's first agent (the oldest), as that agent's own turn.
  {
    const before = modelRecords().length;
    answered("TR1", await dm("TR1", AAD.X, "TR1-MARK hello"), "the reply on the User's agent");
    const records = modelRecords().slice(before);
    same("TR1", records.length, 1, "model calls");
    if (!records[0].prompt.includes("IDENT-X1-MARK") || records[0].prompt.includes("IDENT-X2-MARK")) F("TR1", "the turn did not run as ua-x1 (its identity is not in the prompt)");
    same("TR1", storedIn("TR1-MARK"), { ...nowhere, x1: true }, "where the linked message was stored");
    same("TR1", linksFile().links[AAD.X].lastConversationId, dmOf(AAD.X), "the 1:1 conversation remembered for the reset");
    // With classification off there is no level to reset, whatever the link holds.
    same("TR1", (await linkOf("user-x")).levelReset, null, "levelReset with classification off and a Teams conversation");
    // Code-shaped text inside a message is the message: answered by the agent, not taken for a code.
    answered("TR1", await dm("TR1", AAD.X, "TR1B-MARK ABCD-EFGH-IJKL-MNOP please"), "a message with code-shaped text in it");
    answered("TR1", await dm("TR1", AAD.X, "QRST-UVWX-YZ23-4567 TR1C-MARK"), "a message that starts with code-shaped text");
  }

  // TR2: the chosen agent; another User's and a missing one get the same refusal.
  {
    const put = (agentId) => call("PUT", "/user/teams/link", as("user-x"), { agentId });
    same("TR2", (await put("ua-x2")).status, 200, "choosing ua-x2");
    same("TR2", (await linkOf("user-x")).agentId, "ua-x2", "the chosen agent");
    const before = modelRecords().length;
    answered("TR2", await dm("TR2", AAD.X, "TR2-MARK hello"), "the reply on the chosen agent");
    if (!modelRecords().slice(before)[0]?.prompt.includes("IDENT-X2-MARK")) F("TR2", "the turn did not run as ua-x2");
    same("TR2", storedIn("TR2-MARK"), { ...nowhere, x2: true }, "where the message was stored");
    const others = await put("ua-y1");
    const missing = await put("ua-nope");
    same("TR2", [others.status, others.text], [missing.status, missing.text], "another User's agent and a missing one");
    same("TR2", others.status, 404, "another User's agent");
    same("TR2", (await linkOf("user-x")).agentId, "ua-x2", "the choice after the refusals");
    same("TR2", (await put(5)).status, 422, "an agent id that isn't text");
    same("TR2", (await call("PUT", "/user/teams/link", as("user-y"), { agentId: "ua-y1" })).json?.code, "not_linked", "choosing with no link");
    same("TR2", (await put(null)).status, 200, "back to the default");
  }

  // TA1 to TA7 (#772): /agent in a Teams 1:1 chat. Answered by the gateway, never by a model, never stored.
  {
    const before = modelRecords().length;
    const put = (agentId) => call("PUT", "/user/teams/link", as("user-x"), { agentId });
    // TA1: the list names the person's own agents, oldest first, the one answering marked; nobody else's.
    const [list] = await dm("TA1", AAD.X, "/agent");
    if (!/^Your agents for this chat:\n1\. Xavier one \(answers you now\)\n2\. Xavier two\n3\. Xavier three\nSend \/agent <name> to switch\.$/.test(list ?? "")) F("TA1", `the list: ${JSON.stringify(list)}`);
    if (/Yara|Admin one/.test(list)) F("TA1", "the list names another person's agent");
    // TA2: a switch, by name in any case: saved where the Console reads it, and audited by id.
    same("TA2", await dm("TA2", AAD.X, "/agent xavier TWO"), ["Done: Xavier two answers you here now. MindStone Console shows the same choice."], "switching to Xavier two");
    same("TA2", (await linkOf("user-x")).agentId, "ua-x2", "the Console's view after a Teams switch");
    const switched = audits().filter((line) => line.includes('"teams_agent_switched"'));
    same("TA2", switched.length, 1, "audit lines for the switch");
    same("TA2", [switched[0].includes('"userId":"user-x"'), switched[0].includes('"role":"user"'), switched[0].includes('"from":null'), switched[0].includes('"to":"ua-x2"'), switched[0].includes("xavier TWO")], [true, true, true, true, false], "the switch's audit line (ids and the role, never the message)");
    answered("TA2", await dm("TA2", AAD.X, "TA2-MARK hello"), "a message after the switch");
    same("TA2", storedIn("TA2-MARK"), { ...nowhere, x2: true }, "where the next message went");
    // TA3: a choice made in the Console is the one /agent shows (not the default, Xavier one, nor the last Teams switch).
    same("TA3", (await put("ua-x3")).status, 200, "choosing Xavier three in the Console");
    const [after] = await dm("TA3", AAD.X, "/agent");
    if (!(after ?? "").includes("3. Xavier three (answers you now)") || /Xavier (one|two) \(answers/.test(after ?? "")) F("TA3", `the list after a Console choice: ${JSON.stringify(after)}`);
    // TA4: another person's agent, and a name nobody has: one answer, and nothing switches.
    const other = await dm("TA4", AAD.X, "/agent Yara one");
    const missing = await dm("TA4", AAD.X, "/agent nobody-by-this-name");
    same("TA4", [other, missing], [[T.TEAMS_AGENT_NONE_TEXT], [T.TEAMS_AGENT_NONE_TEXT]], "another person's agent and a missing one");
    same("TA4", (await linkOf("user-x")).agentId, "ua-x3", "the choice after the refusals");
    // TA5: a name that matches more than one of the person's agents switches neither and lists only theirs.
    same("TA5", await dm("TA5", AAD.X, "/agent xavier"), ["More than one of your agents matches that: Xavier one, Xavier two, Xavier three. Send /agent with the exact name, or choose in MindStone Console."], "an ambiguous name");
    same("TA5", (await linkOf("user-x")).agentId, "ua-x3", "the choice after an ambiguous name");
    // TA6: in a group chat, never a switch: the 1:1 line when mentioned, nothing otherwise, nothing stored.
    same("TA6", await group("TA6", AAD.X, "/agent Xavier two", true), [T.TEAMS_AGENT_ONLY_DIRECT_TEXT], "/agent in a group chat, mentioned");
    same("TA6", await group("TA6", AAD.X, "/agent Xavier two", false, { reply: false }), [], "/agent in a group chat, not mentioned");
    same("TA6", (await linkOf("user-x")).agentId, "ua-x3", "the choice after /agent in a group chat");
    // TA7: an unlinked sender is told to link first.
    same("TA7", await dm("TA7", AAD.Z, "/agent"), [T.TEAMS_AGENT_LINK_FIRST_TEXT], "/agent from an unlinked sender");
    same("TA1", modelRecords().length, before + 1, "model calls for the /agent rows (only TA2's message)");
    for (const needle of ["/agent xavier", "/agent Yara", "/agent nobody", "/agent Xavier two"]) same("TA1", storedIn(needle), nowhere, `where "${needle}" was stored`);
    same("TA3", (await put(null)).status, 200, "back to the default");
  }

  // TR3: a linked sender's group chat message stays on the connector's agent.
  {
    same("TR3", (await group("TR3", AAD.X, "TR3-MARK hello", true)).length, 1, "replies in the group chat");
    same("TR3", storedIn("TR3-MARK"), { ...nowhere, install: true }, "where the group message was stored");
  }

  // TL4: a code in a group chat.
  {
    const cg = await code("TL4", "user-x");
    same("TL4", await group("TL4", AAD.X, cg, true), [GROUP_LINE], "the reply to a code in a group chat");
    const cg2 = await code("TL4", "user-x");
    same("TL4", await group("TL4", AAD.X, cg2, false, { reply: false }), [], "replies to an unmentioned code in a group chat");
    same("TL4", Object.keys(linksFile().codes).length, 0, "codes left after both were posted in the group chat");
    same("TL4", await dm("TL4", AAD.X, cg2), [INVALID], "a code posted in a group chat, sent again in 1:1");
  }

  // TL3: expired.
  {
    const cy = await code("TL3", "user-y");
    const file = linksFile();
    for (const entry of Object.values(file.codes)) if (entry.userId === "user-y") entry.expiresAt = Date.now() - 1000;
    writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    same("TL3", await dm("TL3", AAD.Y, cy), [INVALID], "an expired code");
    same("TL3", Object.values(linksFile().codes).filter((entry) => entry.userId === "user-y").length, 0, "the expired code was removed");
    same("TL3", (await linkOf("user-y")).linked, false, "user-y after an expired code");
  }

  // TL6: a code from account Y, sent by sender W, links W to Y only.
  {
    const cy2 = await code("TL6", "user-y");
    same("TL6", await dm("TL6", AAD.W, cy2), [LINKED], "the reply to Y's code from W");
    const links = Object.fromEntries((await adminLinks()).map((l) => [l.senderAadObjectId, l.userId]));
    same("TL6", links, { [AAD.X]: "user-x", [AAD.W]: "user-y" }, "the links");
    const before = modelRecords().length;
    answered("TL6", await dm("TL6", AAD.W, "TL6-MARK hello"), "W's message");
    if (!modelRecords().slice(before)[0]?.prompt.includes("IDENT-Y1-MARK")) F("TL6", "W's turn did not run on user-y's agent");
    same("TL6", storedIn("TL6-MARK"), { ...nowhere, y1: true }, "where W's message was stored");
    // Promoted to Admin: their default becomes the connector's agent; demoted again, their own.
    same("TL6", (await linkOf("user-y", "admin")).defaultAgentId, null, "user-y's default as an Admin");
    same("TL6", await dm("TL6", AAD.W, "TL6B-MARK hello").then((r) => r.length), 1, "W's message after the promote");
    same("TL6", storedIn("TL6B-MARK"), { ...nowhere, install: true }, "where W's message went after the promote");
    same("TL6", (await linkOf("user-y", "user")).defaultAgentId, "ua-y1", "user-y's default as a User again");
  }

  // TL8: one link per account. Y's next code, sent by Y, moves user-y's link from W to Y.
  {
    const cy3 = await code("TL8", "user-y");
    same("TL8", await dm("TL8", AAD.Y, cy3), [LINKED], "Y's code from Y");
    const links = Object.fromEntries((await adminLinks()).map((l) => [l.senderAadObjectId, l.userId]));
    same("TL8", links, { [AAD.X]: "user-x", [AAD.Y]: "user-y" }, "the links after the account linked again");
    same("TL8", await dm("TL8", AAD.W, "TL8-MARK hello").then((r) => r.length), 1, "W's next message");
    same("TL8", storedIn("TL8-MARK"), { ...nowhere, install: true }, "where W's message went after the link moved");
  }

  // TL7: a sender not on allowedSenders is never answered and never links.
  {
    const cz = await code("TL7", "user-z");
    same("TL7", await dm("TL7", AAD.U, cz, { reply: false }), [], "replies to a sender not on allowedSenders");
    same("TL7", Object.values(linksFile().codes).filter((entry) => entry.userId === "user-z").length, 1, "the code after an unlisted sender sent it");
    same("TL7", (await linkOf("user-z")).linked, false, "user-z after an unlisted sender sent its code");
  }

  // TL5: rate limits. user-z has asked for one code (TL7): four more are allowed, the sixth isn't.
  {
    for (let i = 2; i <= 5; i++) same("TL5", (await issue("user-z")).status, 200, `code ${i} of 5`);
    const sixth = await issue("user-z");
    same("TL5", [sixth.status, sixth.json?.code], [429, "rate_limited"], "the sixth code in 10 minutes");
    const live = codes[codes.length - 1]; // the fifth: one live code per account
    // Z sent one confirm in TL2: four wrong codes make five, so the live code is the sixth attempt.
    for (let i = 0; i < 4; i++) same("TL5", await dm("TL5", AAD.Z, "AAAA-BBBB-CCCC-DDDD"), [INVALID], `wrong code ${i + 1}`);
    same("TL5", await dm("TL5", AAD.Z, live), [RATE], "a live code as a sender's sixth attempt");
    same("TL5", (await linkOf("user-z")).linked, false, "user-z after the limit");
    // The control: the same code from another sender links (the refusal was the limit, not the code).
    same("TL5", await dm("TL5", AAD.V, live), [LINKED], "the same code from a sender under the limit");
  }

  // TR4: an Admin's default is the connector's agent.
  {
    const ca = await code("TR4", "user-a", "admin");
    same("TR4", await dm("TR4", AAD.A, ca), [LINKED], "an Admin's code");
    const before = modelRecords().length;
    answered("TR4", await dm("TR4", AAD.A, "TR4-MARK hello"), "the Admin's message");
    if (/IDENT-[A-Z][0-9]-MARK/.test(modelRecords().slice(before)[0]?.prompt ?? "")) F("TR4", "the Admin's turn ran on a User agent");
    same("TR4", holding(filesUnder(userStore("ua-a1")), "TR4-MARK").length, 0, "the Admin's own agent's files");
    // TA8 (#772): an Admin's /agent: the shared agent first, then their own; "shared" chooses it back.
    const [adminList] = await dm("TA8", AAD.A, "/agent");
    same("TA8", adminList, "Your agents for this chat:\n1. the shared agent (send /agent shared) (answers you now)\n2. Admin one\nSend /agent <name> to switch.", "an Admin's list");
    same("TA8", await dm("TA8", AAD.A, "/agent admin one"), ["Done: Admin one answers you here now. MindStone Console shows the same choice."], "an Admin choosing their own agent");
    same("TA8", await dm("TA8", AAD.A, "/agent shared"), ["Done: the shared agent answers you here now. MindStone Console shows the same choice."], "an Admin choosing the shared agent");
    same("TA8", (await linkOf("user-a", "admin")).agentId, null, "the Admin's choice after /agent shared");
    same("TR4", storedIn("TR4-MARK"), { ...nowhere, install: true }, "where the Admin's message was stored");
  }

  // TR12 (#779 parity, on #772): a choice made with /agent that is later removed. Teams answers it by the split the
  // Console's turn uses: the Console gives one answer (the owner check's 404 agent_unavailable, as for every exact
  // `mindstone/ua-...` a User can't use) to a User's removed agent, another User's agent and an unknown id, so Teams
  // gives its one line to all three (TR5, next, has the other two); nothing stored, no model call.
  // #779's other half (#675's named answer for a configured agent Users could use that an Admin removed) can't arise in
  // Teams: /agent offers only the person's own agents (and an Admin's "shared"), and the Teams turn takes only those.
  {
    same("TR12", await dm("TR12", AAD.X, "/agent xavier two"), ["Done: Xavier two answers you here now. MindStone Console shows the same choice."], "choosing Xavier two with /agent");
    same("TR12", (await linkOf("user-x")).agentId, "ua-x2", "the choice /agent stored");
    // The removal takes the etag read with the agent (If-Match, from the list), as the Console sends it.
    const read = await call("GET", "/user/agents", as("user-x"));
    const etag = read.json?.agents?.find((agent) => agent.id === "ua-x2")?.etag;
    if (read.status !== 200 || !etag) F("TR12", `reading Xavier two before its removal: ${read.status} ${read.text}`);
    const removed = await call("DELETE", "/user/agents/ua-x2", { ...as("user-x"), "if-match": etag });
    if (removed.status >= 300) F("TR12", `removing Xavier two: ${removed.status} ${removed.text}`);
    const listed = await call("GET", "/user/agents", as("user-x"));
    if (listed.text.includes('"ua-x2"')) F("TR12", `Xavier two is still listed after its removal: ${listed.text}`);
    const before = modelRecords().length;
    same("TR12", await dm("TR12", AAD.X, "TR12-MARK hello"), [UNAVAILABLE], "the Teams reply after the chosen agent was removed");
    same("TR12", modelRecords().length, before, "model calls for the removed choice");
    same("TR12", storedIn("TR12-MARK"), nowhere, "where the message to the removed choice was stored");
    // The Console's turn for the same three, as the Console sends it (chat scope, signed, the model named).
    const consoleTurn = async (model) => {
      const identity = { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-x", "x-mindstone-conversation-id": "tr12-console" };
      const body = { model, messages: [{ role: "user", content: "TR12-CONSOLE hello" }] };
      const res = await fetch(`${BASE}/v1/chat/completions`, { method: "POST", headers: { authorization: `Bearer ${process.env.TL_GATEWAY_TOKEN}`, "content-type": "application/json", ...signedHeaders({ privateKey, headers: identity, scope: "chat", model }) }, body: JSON.stringify(body) });
      const json = await res.json().catch(() => null);
      // Apart from the response's id, its timestamp and the echoed request model (#779's own comparison).
      if (json && typeof json === "object") { delete json.id; delete json.created; delete json.model; }
      return { status: res.status, body: json };
    };
    const removedAnswer = await consoleTurn("mindstone/ua-x2");
    const othersAnswer = await consoleTurn("mindstone/ua-y1");
    const unknownAnswer = await consoleTurn("mindstone/ua-nope");
    // The answer itself, not only its sameness: an exact `mindstone/ua-...` keeps its own answer (#779), the owner
    // check's 404 agent_unavailable, nothing stored. An identity refusal, a route that's off or a config error would
    // match three times too.
    same("TR12", [removedAnswer.status, removedAnswer.body?.error?.code, removedAnswer.body?.error?.message], [404, gw.AGENT_UNAVAILABLE_CODE, gw.AGENT_UNAVAILABLE_TEXT], "the Console's answer for the removed agent");
    same("TR12", removedAnswer, othersAnswer, "the Console's answer for a removed agent and for another User's (one answer)");
    same("TR12", removedAnswer, unknownAnswer, "the Console's answer for a removed agent and for an unknown id (one answer)");
    same("TR12", modelRecords().length, before, "model calls for the Console's three turns");
    same("TR12", storedIn("TR12-CONSOLE"), nowhere, "where the Console's refused turns were stored");
    same("TR12", (await call("PUT", "/user/teams/link", as("user-x"), { agentId: null })).status, 200, "back to the default");
  }

  // TR5: a chosen agent that is no longer the User's: the fixed line, nothing stored, no model call.
  {
    const file = linksFile();
    file.links[AAD.X].agentId = "ua-y1";
    writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    const before = modelRecords().length;
    same("TR5", await dm("TR5", AAD.X, "TR5-MARK hello"), [UNAVAILABLE], "the reply for another User's agent");
    file.links[AAD.X].agentId = "ua-gone";
    writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    same("TR5", await dm("TR5", AAD.X, "TR5-MARK again"), [UNAVAILABLE], "the reply for a missing agent");
    same("TR5", modelRecords().length, before, "model calls");
    same("TR5", (await linkOf("user-x")).agentAvailable, false, "the link state with the chosen agent gone");
    // The User's own agent on a model the install doesn't have: answered in words, nothing stored, no model call.
    same("TR5", (await call("PUT", "/user/teams/link", as("user-x"), { agentId: "ua-x3" })).status, 200, "choosing ua-x3");
    const noModel = await dm("TR5", AAD.X, "TR5B-MARK hello");
    if (noModel.length !== 1 || String(noModel[0]).startsWith("CHAT-REPLY-OK") || !/model/i.test(String(noModel[0]))) F("TR5", `the reply for an agent with no model: ${JSON.stringify(noModel)}`);
    same("TR5", modelRecords().length, before, "model calls after the agent with no model");
    same("TR5", storedIn("TR5B-MARK"), nowhere, "where the message to an agent with no model was stored");
    same("TR5", storedIn("TR5-MARK"), nowhere, "where the refused messages were stored");
    same("TR5", (await call("PUT", "/user/teams/link", as("user-x"), { agentId: null })).status, 200, "back to the default");
  }

  // TR6: the Admin's revoke (the Console's call when it disables or deletes an account).
  {
    const revoked = await call("DELETE", "/admin/teams/links/user-x", as("user-a", "admin"));
    same("TR6", [revoked.status, revoked.json?.removed], [200, true], "the revoke");
    answered("TR6", await dm("TR6", AAD.X, "TR6-MARK hello"), "the next message");
    same("TR6", storedIn("TR6-MARK"), { ...nowhere, install: true }, "where the next message was stored");
    same("TR6", (await call("DELETE", "/admin/teams/links/user-x", as("user-a", "admin"))).json?.removed, false, "a second revoke");
    if (!audits().some((line) => line.includes('"teams_link_revoked"') && line.includes('"user-x"'))) F("TR6", "no teams_link_revoked audit line");
  }

  // TL11: a live code inside other text, in a 1:1 chat: thrown away, never stored, never given to a model.
  {
    const cy4 = await code("TL11", "user-y");
    const before = modelRecords().length;
    same("TL11", await dm("TL11", AAD.Y, `TL11-MARK here is my code ${cy4} thanks`), [T.TEAMS_LINK_ALONE_TEXT], "a live code inside other text");
    same("TL11", modelRecords().length, before, "model calls");
    same("TL11", storedIn("TL11-MARK"), nowhere, "where the message was stored");
    same("TL11", Object.values(linksFile().codes).filter((entry) => entry.userId === "user-y").length, 0, "user-y's codes after it");
    same("TL11", await dm("TL11", AAD.Y, cy4), [INVALID], "the same code sent alone afterwards");
    same("TL11", (await linkOf("user-y")).linked, true, "user-y is still linked to Y");
  }

  // TA10 to TA17 (#772): names that begin like another, the whole message as the command, a blank name, rich text,
  // a choice that is gone, an Admin's "shared" beside their own agent named Shared, and an audit line that fails.
  {
    const before = modelRecords().length;
    const choiceOfY = async () => (await linkOf("user-y")).agentId;
    const done = (name) => [`Done: ${name} answers you here now. MindStone Console shows the same choice.`];
    const listY = (marked) => ["Yara one", "Al", "Alpha", "Shared", "Shared two"].map((name, index) => `${index + 1}. ${name}${name === marked ? " (answers you now)" : ""}`).join("\n");
    same("TA10", (await linkOf("user-y")).linked, true, "user-y is linked to Y");
    // TA10: an exact name wins over a longer one it begins.
    same("TA10", await dm("TA10", AAD.Y, "/agent al"), done("Al"), "an exact name that begins another");
    same("TA10", await choiceOfY(), "ua-y2", "the choice after /agent al");
    // TA11: the start of a name is enough when only one of the person's agents begins that way.
    same("TA11", await dm("TA11", AAD.Y, "/agent alp"), done("Alpha"), "a start of a name only one agent has");
    same("TA11", await choiceOfY(), "ua-y3", "the choice after /agent alp");
    // TA12: /agent inside other text is ordinary text: answered by the agent, nothing switched.
    answered("TA12", await dm("TA12", AAD.Y, "TA12-MARK see /agent Al"), "/agent inside other text");
    same("TA12", await choiceOfY(), "ua-y3", "the choice after /agent inside other text");
    // TA13: a blank name (two spaces and an invisible character, which the connector's trim keeps) is the list.
    same("TA13", await dm("TA13", AAD.Y, "/agent  ​"), [`Your agents for this chat:\n${listY("Alpha")}\nSend /agent <name> to switch.`], "a blank name");
    same("TA13", await choiceOfY(), "ua-y3", "the choice after a blank name");
    // TA14: rich text is read as typed: tags don't hide the command from the gateway (or send it to a model).
    same("TA14", await dm("TA14", AAD.Y, "<p>/agent</p>"), [`Your agents for this chat:\n${listY("Alpha")}\nSend /agent <name> to switch.`], "/agent in rich text");
    // TA15: a choice that is gone is said plainly (Teams refuses messages until there's another), and /agent fixes it.
    {
      const file = linksFile();
      file.links[AAD.Y].agentId = "ua-gone";
      writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    }
    same("TA15", await dm("TA15", AAD.Y, "/agent"), [`The agent you chose for Teams isn't available. Your agents for this chat:\n${listY()}\nSend /agent <name> to choose another.`], "the list with the choice gone");
    same("TA15", await dm("TA15", AAD.Y, "/agent YARA ONE"), done("Yara one"), "choosing again");
    same("TA15", await choiceOfY(), "ua-y1", "the choice after choosing again");
    // TA16: an Admin's "shared" is always the shared agent, even beside their own agent named Shared; a User's
    // "shared" is their own agent of that name. The audit line says which role the switch was made as.
    same("TA16", (await linkOf("user-y", "admin")).linked, true, "user-y as an Admin");
    same("TA16", await dm("TA16", AAD.Y, "/agent Shared"), done("the shared agent"), "an Admin's /agent Shared beside their own Shared");
    same("TA16", (await linkOf("user-y", "admin")).agentId, null, "the Admin's choice after /agent Shared");
    same("TA16", await dm("TA16", AAD.Y, "/agent sh"), ["More than one of your agents matches that: the shared agent (/agent shared), Shared, Shared two. Send /agent with the exact name, or choose in MindStone Console."], "an Admin's ambiguous start of shared");
    const asAdmin = audits().filter((line) => line.includes('"teams_agent_switched"')).at(-1) ?? "";
    same("TA16", [asAdmin.includes('"userId":"user-y"'), asAdmin.includes('"role":"admin"'), asAdmin.includes('"to":null')], [true, true, true], "the Admin's switch audit line");
    same("TA16", (await linkOf("user-y", "user")).linked, true, "user-y as a User again");
    same("TA16", await dm("TA16", AAD.Y, "/agent shared"), done("Shared"), "a User's /agent shared");
    same("TA16", await choiceOfY(), "ua-y4", "the User's choice after /agent shared");
    // TA17: a switch whose audit line can't be written: refused, nothing switched, and the links file isn't blamed.
    {
      const statusFile = join(DATA, "connectors", "teams", "status.json");
      const lastError = () => (existsSync(statusFile) ? JSON.parse(readFileSync(statusFile, "utf8")).lastError ?? null : null);
      const errorBefore = lastError();
      const auditFile = join(DATA, "admin", "audit.jsonl");
      chmodSync(auditFile, 0o400);
      let reply;
      try {
        reply = await dm("TA17", AAD.Y, "/agent al");
      } finally {
        chmodSync(auditFile, 0o600);
      }
      same("TA17", reply, [T.TEAMS_LINK_BROKEN_TEXT], "a switch with the audit unwritable");
      same("TA17", await choiceOfY(), "ua-y4", "the choice after a switch with the audit unwritable");
      const errorAfter = lastError();
      if (errorAfter !== errorBefore && String(errorAfter).includes("links file")) F("TA17", `the status blames the links file: ${errorAfter}`);
    }
    // TA20: a switch audited but not saved (the links file can't be replaced): a second line says nothing switched.
    // Only the links file is made unreplaceable (macOS's immutable flag): the reply queue shares its folder.
    if (process.platform === "darwin") {
      const links = join(DATA, "connectors", "teams", "links.json");
      const auditLines = () => readFileSync(join(DATA, "admin", "audit.jsonl"), "utf8").split("\n").filter(Boolean);
      const auditsBefore = auditLines().length;
      execFileSync("chflags", ["uchg", links]);
      let reply;
      try {
        reply = await dm("TA20", AAD.Y, "/agent al");
      } finally {
        execFileSync("chflags", ["nouchg", links]);
      }
      same("TA20", reply, [T.TEAMS_LINK_BROKEN_TEXT], "a switch whose choice can't be saved");
      same("TA20", await choiceOfY(), "ua-y4", "the choice after a switch that wasn't saved");
      const added = auditLines().slice(auditsBefore).map((line) => JSON.parse(line));
      same("TA20", added.map((line) => line.action), ["teams_agent_switched", "teams_agent_switch_not_saved"], "the audit lines of a switch that wasn't saved");
      same("TA20", Object.keys(added[1] ?? {}).sort(), ["action", "at", "reason", "source", "userId"], "what the not-saved line holds");
      same("TA20", [added[1]?.userId, added[1]?.reason], ["user-y", "links_file"], "the not-saved line's account and reason");
    } else {
      // Linux has no unprivileged immutable flag; the mutation check skips this row's mutant there.
      console.log("TA20 skipped: it needs macOS (chflags uchg)");
    }
    // TA18: a rich-text message of several paragraphs that starts with /agent is ordinary text, as typed lines are.
    answered("TA18", await dm("TA18", AAD.Y, "<p>/agent</p><p>TA18-MARK tell me about the Alpha project</p><p>thanks</p>"), "a rich-text message of three paragraphs");
    same("TA18", await choiceOfY(), "ua-y4", "the choice after a three-paragraph message");
    // TA18: two paragraphs, /agent and a name, are /agent <name>, as two typed lines are.
    same("TA18", await dm("TA18", AAD.Y, "<p>/agent</p><p>Yara one</p>"), done("Yara one"), "/agent and a name in two paragraphs");
    same("TA18", await choiceOfY(), "ua-y1", "the choice after two paragraphs");
    same("TA10", modelRecords().length, before + 2, "model calls for TA10 to TA18 (only TA12's and TA18's messages)");
    // TA21: a long rich-text message that starts with /agent but isn't one (a name over two paragraphs, between two
    // long runs of spaces) is answered quickly: the parse doesn't backtrack.
    {
      const started = Date.now();
      answered("TA21", await dm("TA21", AAD.Y, `<p>/agent${"<i></i>".repeat(2000)}a${"<i></i>".repeat(2000)}</p><p>TA21-MARK</p>`), "a 28,000-character /agent message over two paragraphs");
      const took = Date.now() - started;
      if (took > 10_000) F("TA21", `the long /agent message took ${took} ms`);
    }
    same("TA10", (await call("PUT", "/user/teams/link", as("user-y"), { agentId: null })).status, 200, "user-y back to the default");
  }

  // TA19 (#772): a choice that is gone, for an account with no agents of its own (V is linked to user-z in TL5).
  {
    const file = linksFile();
    same("TA19", file.links[AAD.V]?.userId, "user-z", "V's link");
    file.links[AAD.V].agentId = "ua-gone";
    writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    same("TA19", await dm("TA19", AAD.V, "/agent"), ["The agent you chose for Teams isn't available, and you have no agents of your own to choose. Make one in MindStone Console."], "the list with the choice gone and no agents");
    delete file.links[AAD.V].agentId;
    writeFileSync(join(DATA, "connectors", "teams", "links.json"), JSON.stringify(file, null, 2));
    same("TA19", await dm("TA19", AAD.V, "/agent"), ["You have no agents of your own yet, so the shared agent answers you here. Make one in MindStone Console."], "the list with no agents");
  }

  // TL14: a live code typed another way (spaces, no separators, inside other text with an en dash): never confirmed,
  // and thrown away, never stored, never given to a model. Z is past its confirm limit (TL5): the discard check has none.
  for (const [index, [label, shape]] of [
    ["with spaces", (c) => c.replace(/-/g, " ")],
    ["with no separators", (c) => c.replace(/-/g, "")],
    ["with en dashes inside other text", (c) => `TL14-MARK my code is ${c.replace(/-/g, "\u2013")} ok`],
    ["after other four-letter words", (c) => `TL14-MARK will meet ${c.replace(/-/g, " ")} soon`],
    ["in angle brackets", (c) => `TL14-MARK <${c}>`],
    ["with an HTML entity for each dash", (c) => `TL14-MARK ${c.replace(/-/g, "&#8211;")}`],
    ["with a named HTML entity for each dash", (c) => `TL14-MARK ${c.replace(/-/g, "&ndash;")}`],
    ["with slashes", (c) => `TL14-MARK ${c.replace(/-/g, "/")}`],
    ["in full-width forms", (c) => `TL14-MARK ${c.replace(/[A-Z0-9-]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) + 0xfee0))}`],
    ["with a zero-width space inside a group", (c) => `TL14-MARK ${c.slice(0, 2)}\u200b${c.slice(2)}`],
    ["in escaped brackets, in full-width forms", (c) => `TL14-MARK &lt;${c.replace(/[A-Z0-9-]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) + 0xfee0))}&gt;`],
  ].entries()) {
    const account = `user-q-${index}`;
    const live = await code("TL14", account);
    const before = modelRecords().length;
    same("TL14", await dm("TL14", AAD.Z, shape(live)), [T.TEAMS_LINK_ALONE_TEXT], `a live code ${label}`);
    same("TL14", modelRecords().length, before, `model calls for a live code ${label}`);
    same("TL14", Object.values(linksFile().codes).filter((entry) => entry.userId === account).length, 0, `${account}'s codes after a live code ${label}`);
  }
  // Digits typed for the letters O, I and B (a code has none of 0, 1 or 8): the code is still seen. Accounts are
  // tried until one's code holds an O or a B (so the 0 and 8 folds are needed: a code whose only such letter is I is
  // still seen through the 1 fold) and an I. About 25% of codes hold both (measured over 200,000), so 40 tries fail about 0.001% of the time.
  let foldable;
  for (let i = 1; i <= 40 && !foldable; i++) {
    const live = await code("TL14", `user-fold-${i}`);
    if (/[OB]/.test(live) && /I/.test(live)) foldable = { live, account: `user-fold-${i}` };
  }
  if (!foldable) F("TL14", "no code with an O or a B and an I in 40 tries");
  // And one with an L and an I, typed with a 1 for every L (the I stays a letter): reading every 1 as I, then every I
  // as L, would miss it. About 15% of codes hold both, so 40 tries fail about 0.13% of the time.
  let withL;
  for (let i = 1; i <= 40 && !withL; i++) {
    const live = await code("TL14", `user-fold-l-${i}`);
    if (/L/.test(live) && /I/.test(live)) withL = { live, account: `user-fold-l-${i}` };
  }
  if (!withL) F("TL14", "no code with both L and I in 40 tries");
  const beforeL = modelRecords().length;
  same("TL14", await dm("TL14", AAD.Z, `TL14-MARK ${withL.live.replace(/L/g, "1")}`), [T.TEAMS_LINK_ALONE_TEXT], "a live code with a 1 for every L");
  same("TL14", modelRecords().length, beforeL, "model calls for a live code with a 1 for every L");
  const beforeFold = modelRecords().length;
  same("TL14", await dm("TL14", AAD.Z, `TL14-MARK ${foldable.live.replace(/O/g, "0").replace(/I/g, "1").replace(/B/g, "8")}`), [T.TEAMS_LINK_ALONE_TEXT], "a live code with digits for O, I and B");
  same("TL14", modelRecords().length, beforeFold, "model calls for a live code with digits for letters");
  same("TL14", Object.values(linksFile().codes).filter((entry) => entry.userId === foldable.account).length, 0, "that code after it");
  same("TL14", storedIn("TL14-MARK"), nowhere, "where the messages with a live code were stored");

  // TL15b: an escaped "<" the person typed is text, never a tag: a code sent after one is not confirmed.
  {
    const cy = await code("TL15", "user-fold-esc");
    same("TL15", await dm("TL15", AAD.Z, `&lt;note to self&gt; ${cy}`), [T.TEAMS_LINK_ALONE_TEXT], "a code after an escaped <...>");
  }

  // TL15: one long message (a run of "<", the kind that makes a careless tag strip backtrack) is answered quickly.
  {
    const started = Date.now();
    answered("TL15", await dm("TL15", AAD.Z, `TL15-MARK ${"<".repeat(100_000)}`), "a 100,000-character run of <");
    const took = Date.now() - started;
    if (took > 10_000) F("TL15", `the long message took ${took} ms`);
  }
  same("TL14", (await linkOf("user-q-0")).linked, false, "user-q-0 after its code was thrown away");

  // TR7: the User's unlink.
  {
    const removed = await call("DELETE", "/user/teams/link", as("user-y"));
    same("TR7", [removed.status, removed.json?.removed], [200, true], "the unlink");
    answered("TR7", await dm("TR7", AAD.Y, "TR7-MARK hello"), "the next message");
    same("TR7", storedIn("TR7-MARK"), { ...nowhere, install: true }, "where the next message was stored");
  }

  // TR8: access.
  {
    same("TR8", (await call("POST", "/user/teams/link-code", as("user-x"), undefined, { signed: false })).status, 401, "an unsigned code request");
    same("TR8", (await call("GET", "/admin/teams/links", as("user-x"))).status, 403, "a User listing links");
    same("TR8", (await call("DELETE", "/admin/teams/links/user-a", as("user-x"))).status, 403, "a User revoking a link");
    const off = await call("POST", "/user/agents/ua-x1/classification/reset", as("user-x"));
    const unknown = await call("POST", "/user/agents/ua-x1/nothing-here", as("user-x"));
    same("TR8", [off.status, off.text], [unknown.status, unknown.text], "the reset with classification off, beside an unknown route");
  }

  // TR10: a links file that can't be read. A linked sender (V, linked to user-z in TL5) is never answered as an
  // unlinked one: one fixed line, nothing stored, no model call.
  {
    const path = join(DATA, "connectors", "teams", "links.json");
    const saved = readFileSync(path, "utf8");
    writeFileSync(path, "{ not json");
    const before = modelRecords().length;
    same("TR10", await dm("TR10", AAD.V, "TR10-MARK hello"), [T.TEAMS_LINK_BROKEN_TEXT], "the reply with the links file broken");
    same("TR10", modelRecords().length, before, "model calls");
    same("TR10", storedIn("TR10-MARK"), nowhere, "where the message was stored");
    same("TR10", (await issue("user-x")).status, 503, "a code request with the links file broken");
    // Code-shaped text from an unlinked sender can't be checked either: never passed on to a model or stored.
    same("TR10", await dm("TR10", AAD.Z, "TR10B-MARK AAAA-BBBB-CCCC-DDDD please"), [T.TEAMS_LINK_BROKEN_TEXT], "code-shaped text with the links file broken");
    same("TR10", modelRecords().length, before, "model calls after the code-shaped text");
    same("TR10", storedIn("TR10B-MARK"), nowhere, "where the code-shaped text was stored");
    writeFileSync(path, saved);
  }

  // TL9: no code anywhere.
  {
    const files = [...filesUnder(process.env.MINDSTONE_AGENT_RUNTIME_DIR), ...filesUnder(LOG_DIR)];
    for (const shown of codes) {
      const canonical = shown.replace(/-/g, "");
      for (const form of [shown, canonical, canonical.toLowerCase(), shown.replace(/-/g, " "), shown.replace(/-/g, "\u2013")]) {
        const found = holding(files, form);
        if (found.length) F("TL9", `a code was written to ${found.join(", ")}`);
      }
    }
    console.log(`TL9 ok: ${codes.length} codes, ${files.length} files`);
  }
  console.log("links ok");
} else if (PHASE === "reset") {
  // TR9: the owner reset, with classification on. A new process: the confirm limits start again.
  const cx = await code("TR9", "user-x");
  // A rich-text paste with en dashes is the code as shown: it confirms.
  same("TR9", await dm("TR9", AAD.X, `<p>${cx.replace(/-/g, "\u2013")}</p>`), [LINKED], "relinking X from a rich-text paste with en dashes");
  await dm("TR9", AAD.X, "TR9-BEFORE hello");
  // The link state offers the reset on the agent the Teams chat uses (what the Console's button reads).
  same("TR9", (await linkOf("user-x")).levelReset, { agentId: "ua-x1" }, "levelReset with classification on and a Teams conversation");
  // A linked account with no agent of its own, given a Teams conversation so the row reaches its own guard.
  {
    const path = join(DATA, "connectors", "teams", "links.json");
    const saved = readFileSync(path, "utf8");
    const file = JSON.parse(saved);
    Object.values(file.links).find((entry) => entry.userId === "user-z").lastConversationId = "a:probe-z";
    writeFileSync(path, JSON.stringify(file, null, 2));
    same("TR9", (await linkOf("user-z")).levelReset, null, "levelReset for a linked account with no agent of its own");
    writeFileSync(path, saved);
  }
  // Null when the agent Teams uses isn't the caller's own (answered as for an agent that doesn't exist: nothing named).
  {
    const path = join(DATA, "connectors", "teams", "links.json");
    const saved = readFileSync(path, "utf8");
    const file = JSON.parse(saved);
    file.links[AAD.X].agentId = "ua-y1";
    writeFileSync(path, JSON.stringify(file, null, 2));
    same("TR9", (await linkOf("user-x")).levelReset, null, "levelReset with the chosen agent another person's");
    writeFileSync(path, saved);
  }
  // Null when the link has no Teams conversation yet (linked, an agent of its own, nothing sent).
  const cyReset = await code("TR9", "user-y");
  same("TR9", await dm("TR9", AAD.Y, cyReset), [LINKED], "relinking Y");
  same("TR9", (await linkOf("user-y")).levelReset, null, "levelReset with no Teams conversation yet");
  const before = holding(filesUnder(userStore("ua-x1")), "TR9-BEFORE");
  if (before.length === 0) F("TR9", "the message before the reset was not stored in ua-x1");
  const reset = await call("POST", "/user/agents/ua-x1/classification/reset", as("user-x"));
  same("TR9", [reset.status, reset.json?.generation], [200, 1], "the owner's reset");
  const resetLine = audits().filter((line) => line.includes('"user_classification_session_reset"')).at(-1) ?? "";
  same("TR9", [resetLine.includes('"userId":"user-x"'), resetLine.includes('"agentId":"ua-x1"'), resetLine.includes('"generation":1')], [true, true, true], "the owner's reset audit line");
  const others = await call("POST", "/user/agents/ua-y1/classification/reset", as("user-x"));
  const missing = await call("POST", "/user/agents/ua-nope/classification/reset", as("user-x"));
  same("TR9", [others.status, others.text], [missing.status, missing.text], "another User's agent and a missing one");
  same("TR9", others.status, 404, "another User's agent");
  same("TR9", (await call("POST", "/user/agents/ua-y1/classification/reset", as("user-y"))).json?.code, "no_conversation", "an owner with no Teams conversation");
  await dm("TR9", AAD.X, "TR9-AFTER hello");
  const after = holding(filesUnder(userStore("ua-x1")), "TR9-AFTER");
  if (after.length === 0) F("TR9", "the message after the reset was not stored in ua-x1");
  // The session transcripts only (a memory or vector index holds every session's words).
  const sessionFiles = (list) => list.filter((file) => file.includes("/transcripts/") && file.endsWith(".jsonl"));
  if (sessionFiles(before).length === 0 || sessionFiles(after).length === 0) F("TR9", `no transcript holds the messages: ${before.join(", ")} / ${after.join(", ")}`);
  const overlap = sessionFiles(after).filter((file) => sessionFiles(before).includes(file) && readFileSync(file).includes("TR9-BEFORE"));
  if (overlap.length) F("TR9", `the message after the reset is in the same session file as the one before: ${overlap.join(", ")}`);
  same("TR9", storedIn("TR9-AFTER").install, false, "the install store after the reset");
  // TR11: after the reset, each of the owner's conversation routes reaches what the next Teams turn reads, under the
  // rotated key (conversationTurnKey, #782): one row per route, the route writes or reads, then a real Teams turn.
  {
    const conversation = encodeURIComponent(`teams:${dmOf(AAD.X)}`);
    const notePath = `/user/agents/ua-x1/conversations/${conversation}/working-note`;
    const planPath = `/user/agents/ua-x1/conversations/${conversation}/plan`;
    const lastPrompt = () => modelRecords().at(-1)?.prompt ?? "";
    const NOTE = "TR11-NOTE the venue is Room 7";
    const PLAN = "TR11-PLAN book Room 7";
    // The working note's PUT and GET.
    const put = await call("PUT", notePath, as("user-x"), { items: [{ class: "fact", text: NOTE }] });
    same("TR11", put.status, 200, `the owner's working note PUT after the reset (${put.text})`);
    const shown = await call("GET", notePath, as("user-x"));
    const turnKey = shown.json?.sessionKey;
    same("TR11", [shown.status, typeof turnKey === "string" && turnKey.endsWith(":reset-1"), (shown.json?.items ?? []).map((item) => item.text)], [200, true, [NOTE]], `the owner's working note GET after the reset (${shown.text})`);
    answered("TR11", await dm("TR11", AAD.X, "TR11-TURN1 hello"), "the Teams turn after the note's PUT");
    if (!lastPrompt().includes(NOTE)) F("TR11", "the Teams turn after the reset wasn't given the note the owner's PUT wrote");
    // The working note's DELETE.
    const cleared = await call("DELETE", notePath, as("user-x"));
    same("TR11", [cleared.status, cleared.json?.cleared], [200, true], `the owner's working note DELETE after the reset (${cleared.text})`);
    answered("TR11", await dm("TR11", AAD.X, "TR11-TURN2 hello"), "the Teams turn after the note's DELETE");
    if (lastPrompt().includes("TR11-NOTE")) F("TR11", "the Teams turn after the owner's DELETE was still given the note");
    // The plan's GET: a plan under the turn's key, as the todo tool writes one in a turn.
    const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
    const store = core.pathsForAgent("ua-x1", { config: { multiUser: { enabled: true } } });
    core.writeTodoItems({ sessionKey: turnKey, items: [{ text: PLAN, status: "pending" }] }, store);
    const plan = await call("GET", planPath, as("user-x"));
    same("TR11", [plan.status, (plan.json?.items ?? []).map((item) => item.text)], [200, [PLAN]], `the owner's plan GET after the reset (${plan.text})`);
    answered("TR11", await dm("TR11", AAD.X, "TR11-TURN3 hello"), "the Teams turn with the plan");
    if (!lastPrompt().includes(PLAN)) F("TR11", "control: the Teams turn after the reset wasn't given the plan under its key");
    // A rotations record that can't be read: the plan routes answer 503 (audited), never the old key's plan; a method
    // the route doesn't take is still its 405.
    {
      const rotations = join(userStore("ua-x1"), "classification", "rotations.json");
      const saved = readFileSync(rotations);
      // Counted, not sliced: audits() joins every file under admin/ in folder order, so new lines needn't be last.
      const planUnreadable = () => audits().filter((line) => line.includes('"target":"plan"') && line.includes('"reason":"unreadable"')).length;
      const auditsBefore = planUnreadable();
      writeFileSync(rotations, "nope");
      try {
        const broken = await call("GET", planPath, as("user-x"));
        same("TR11", [broken.status, broken.json?.error], [503, "the plan could not be read"], "the plan GET with the rotations record damaged");
        same("TR11", (await call("DELETE", planPath, as("user-x"))).status, 503, "the plan DELETE with the rotations record damaged");
        same("TR11", (await call("PUT", planPath, as("user-x"), {})).status, 405, "a PUT of the plan with the rotations record damaged");
        same("TR11", planUnreadable() - auditsBefore, 2, "the plan's 503s are audited (GET and DELETE)");
      } finally {
        writeFileSync(rotations, saved);
      }
      same("TR11", (await call("GET", planPath, as("user-x"))).status, 200, "the plan GET once the record is back");
    }
    // The plan's DELETE.
    const planCleared = await call("DELETE", planPath, as("user-x"));
    same("TR11", [planCleared.status, planCleared.json?.cleared], [200, true], `the owner's plan DELETE after the reset (${planCleared.text})`);
    answered("TR11", await dm("TR11", AAD.X, "TR11-TURN4 hello"), "the Teams turn after the plan's DELETE");
    if (lastPrompt().includes("TR11-PLAN")) F("TR11", "the Teams turn after the owner's plan DELETE was still given the plan");
  }
  console.log("reset ok");
} else if (PHASE === "approval") {
  // TL12: with replies held for approval, a linked sender is answered as before linking: a User's private replies are
  // never written to the install's approval queue, which the Admin reads. The person is told: the Console card says
  // so, and so does the bot's confirmation, which is sent at once (a fixed line, no model's words).
  same("TL12", (await linkOf("user-x")).repliesReviewed, true, "the link state says replies are reviewed");
  // With classification on (this phase) and X's Teams conversation from TR9, the reset isn't offered: the shared agent
  // answers while replies are reviewed, so X's own conversation isn't the one in use.
  same("TL12", linksFile().links[AAD.X]?.lastConversationId !== undefined, true, "X still has a Teams conversation (the row's control)");
  same("TL12", (await linkOf("user-x")).levelReset, null, "levelReset while replies are reviewed");
  // Only the allowlisted constant, by its id, may skip review: no other text, and no other id.
  same("TL12", [
    T.unreviewedNoticeAllowed("teams_linked_reviewed", T.TEAMS_LINKED_REVIEWED_TEXT),
    T.unreviewedNoticeAllowed("teams_linked_reviewed", T.TEAMS_LINKED_TEXT),
    T.unreviewedNoticeAllowed("teams_linked_reviewed", `${T.TEAMS_LINKED_REVIEWED_TEXT} `),
    T.unreviewedNoticeAllowed(undefined, T.TEAMS_LINKED_REVIEWED_TEXT),
    T.unreviewedNoticeAllowed("constructor", T.TEAMS_LINKED_REVIEWED_TEXT),
  ], [true, false, false, false, false], "what may skip review");
  // Every other notice waits: a wrong code gets no reply while replies are reviewed.
  same("TL12", await dm("TL12", AAD.Y, "AAAA-BBBB-CCCC-DDDD", { reply: false }), [], "a held notice (a wrong code)");
  const cy = await code("TL12", "user-y");
  same("TL12", await dm("TL12", AAD.Y, cy), [T.TEAMS_LINKED_REVIEWED_TEXT], "the confirmation while replies are reviewed");
  // Audited by its id and the conversation, never by its text.
  const sent = audits().filter((line) => line.includes('"connector_notice_unreviewed"'));
  same("TL12", sent.length, 1, "audit lines for unreviewed notices");
  same("TL12", [sent[0].includes('"notice":"teams_linked_reviewed"'), sent[0].includes(`"conversation":"${dmOf(AAD.Y)}"`), sent[0].includes("reviews Teams replies")], [true, true, false], "the audit line");
  await dm("TL12", AAD.X, "TL12-MARK hello", { reply: false });
  await sleep(3_000);
  same("TL12", storedIn("TL12-MARK"), { ...nowhere, install: true }, "where the held turn was stored");
  const approvals = filesUnder(join(DATA, "approvals"));
  // The control: the held path ran (the connector's agent's draft is waiting in the install's queue).
  if (holding(approvals, "connector_send").length === 0) F("TL12", "no draft was held: the approval path never ran");
  if (holding(approvals, "user:").length > 0) F("TL12", "a User agent's session is in the install's approval queue");
  // TA9 (#772): while replies are reviewed, /agent switches nothing and says why in one allowlisted line (no names).
  {
    const beforeChoice = (await linkOf("user-x")).agentId;
    same("TA9", await dm("TA9", AAD.X, "/agent Xavier two"), [T.TEAMS_AGENT_REVIEWED_TEXT], "/agent while replies are reviewed");
    same("TA9", (await linkOf("user-x")).agentId, beforeChoice, "the choice after /agent while replies are reviewed");
    same("TA9", await group("TA9", AAD.X, "/agent", true), [T.TEAMS_AGENT_ONLY_DIRECT_TEXT], "/agent in a group chat while replies are reviewed");
    same("TA9", [
      T.unreviewedNoticeAllowed("teams_agent_reviewed", T.TEAMS_AGENT_REVIEWED_TEXT),
      T.unreviewedNoticeAllowed("teams_agent_only_direct", T.TEAMS_AGENT_ONLY_DIRECT_TEXT),
      T.unreviewedNoticeAllowed("teams_agent_reviewed", "Your agents for this chat:\n1. Xavier one"),
      T.unreviewedNoticeAllowed("teams_agent_only_direct", T.TEAMS_AGENT_REVIEWED_TEXT),
    ], [true, true, false, false], "what /agent may send without review");
  }

  // TL16: an audit line that can't be written. The link is still made and the code used, but the unreviewed notice
  // isn't sent (no audit line, no unreviewed send), and nothing blames the links file.
  {
    const cw = await code("TL16", "user-w2");
    const auditFile = join(DATA, "admin", "audit.jsonl");
    chmodSync(auditFile, 0o400);
    try {
      same("TL16", await dm("TL16", AAD.W, cw, { reply: false }), [], "the confirmation with the audit unwritable");
    } finally {
      chmodSync(auditFile, 0o600);
    }
    same("TL16", (await linkOf("user-w2")).linked, true, "the link with the audit unwritable");
    const status = JSON.parse(readFileSync(join(DATA, "connectors", "teams", "status.json"), "utf8"));
    if (String(status.lastError ?? "").includes("links file")) F("TL16", `the status blames the links file: ${status.lastError}`);
  }
  console.log("approval ok");
} else if (PHASE === "off") {
  // TL13: with Users' agents off, nothing is taken for a code, and a person's unlink still works (account deletion).
  answered("TL13", await dm("TL13", AAD.X, "AAAA-BBBB-CCCC-DDDD"), "a code-shaped message with Users' agents off");
  answered("TL13", await dm("TL13", AAD.X, "/agent"), "/agent with Users' agents off (an ordinary message)");
  answered("TL13", await dm("TL13", AAD.X, "TL13-MARK hello"), "a linked sender's message with Users' agents off");
  same("TL13", storedIn("TL13-MARK"), { ...nowhere, install: true }, "where it was stored");
  const unlinked = await call("DELETE", "/user/teams/link", as("user-x"));
  same("TL13", [unlinked.status, unlinked.json?.removed], [200, true], "the unlink with Users' agents off");
  same("TL13", Object.values(linksFile().links).some((link) => link.userId === "user-x"), false, "user-x's link after it");
  same("TL13", (await call("GET", "/user/teams/link", as("user-x"))).status, 404, "the other routes with Users' agents off");
  console.log("off ok");
} else {
  F("setup", `unknown phase ${PHASE}`);
}
