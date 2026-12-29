// The test half of scripts/smoke-teams-progress.sh (#784), run by it with the gateway, the Teams stub and the model
// stub already up (except `units`, which needs none). Phases: `units` (PU), `main` (P0 to P3, P3b, P6 to P9, PT;
// threshold 11 s), `approval` (P5, P5b; replies held for approval). Exits 1 at the first failed row, naming it.
import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const PHASE = process.argv[2];
const { BASE, TEAMS_STUB_URL: STUB, DATA } = process.env;
const TENANT = process.env.TEAMS_SMOKE_TENANT_ID;
const BOT_ID = `28:${process.env.TEAMS_SMOKE_APP_ID}`;
const SERVICE_URL = `${STUB}/teams/`;
const SENDER = "0a0a0a0a-0000-4000-8000-00000000000a";

const F = (row, what) => {
  console.error(`FAIL ${row}: ${what}`);
  process.exit(1);
};
const same = (row, got, want, what) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) F(row, `${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

if (PHASE === "units") {
  const teams = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/connectors/teams.js`);
  // PU: the default when unset (or not a valid value), the configured value otherwise.
  same("PU", [teams.teamsStillWorkingAfterMs(undefined), teams.teamsStillWorkingAfterMs({}), teams.teamsStillWorkingAfterMs({ stillWorkingAfterSeconds: 11 }), teams.teamsStillWorkingAfterMs({ stillWorkingAfterSeconds: 9 })], [30000, 30000, 11000, 30000], "the threshold in ms");
  const base = { enabled: true, appId: "11111111-2222-3333-4444-555555555555", tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", tokenFile: "/x" };
  const flagged = (value) => teams.teamsChannelConfigProblems({ ...base, stillWorkingAfterSeconds: value }).some((problem) => problem.field === "stillWorkingAfterSeconds");
  same("PU", [9, 3601, 10.5, "20", 0, -1].map(flagged), [true, true, true, true, true, true], "values the Teams config check refuses");
  same("PU", [10, 30, 3600].map(flagged), [false, false, false], "values the Teams config check accepts");
  same("PU", teams.teamsChannelConfigProblems(base).some((problem) => problem.field === "stillWorkingAfterSeconds"), false, "no problem when unset");
  console.log("units ok");
  process.exit(0);
}

const gw = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const STILL = gw.TEAMS_STILL_WORKING_TEXT;
const sentList = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
const typingList = async () => (await (await fetch(`${STUB}/_test/typing`)).json()).typing;
function activity(conv, type, text, extra = {}) {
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
    text,
    ...extra,
  };
}
const mention = { entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT_ID, name: "MindStone" } }] };
/** Posts one activity through the stub (signed as the Bot Service signs it) and returns when it was sent. */
async function post(row, act) {
  const at = Date.now();
  const res = await fetch(`${STUB}/_test/send`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ target: `${BASE}/api/messages`, activity: act, jwt: {} }) });
  const { status } = await res.json();
  if (status !== 200) F(row, `the gateway answered the activity ${status}`);
  return at;
}
/** What reached a conversation after `since`: replies (text and time) and typing (time, accepted). */
async function seen(conv, since) {
  const replies = (await sentList()).filter((entry) => entry.conversationId === conv && entry.at >= since).map((entry) => ({ text: entry.body.text, at: entry.at }));
  const typing = (await typingList()).filter((entry) => entry.conversationId === conv && entry.at >= since).map((entry) => ({ at: entry.at, accepted: entry.accepted }));
  return { replies, typing };
}
/** Waits until a reply starting with `prefix` reaches the conversation (or the time is up), then `extra` ms more. */
async function untilReply(row, conv, since, prefix, { within = 40_000, extra = 6_000 } = {}) {
  const until = Date.now() + within;
  while (Date.now() < until) {
    const { replies } = await seen(conv, since);
    const reply = replies.find((entry) => String(entry.text).startsWith(prefix));
    if (reply) {
      await sleep(extra);
      return { reply, ...(await seen(conv, since)) };
    }
    await sleep(200);
  }
  F(row, `no reply starting "${prefix}" within ${within} ms: ${JSON.stringify(await seen(conv, since))}`);
}
const auditLines = () => {
  const file = join(DATA, "admin", "audit.jsonl");
  return existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
};

const dm = (name) => `a:dm-progress-${name}`;
const CHANNEL = "19:channel-progress@thread.tacv2";
const GROUP = "19:group-progress@thread.v2";

if (PHASE === "main") {
  // P7: a group message the bot doesn't answer (not mentioned): nothing, typing included.
  {
    const since = await post("P7", activity(GROUP, "groupChat", "P7 hello, not for the bot"));
    await sleep(3_000);
    same("P7", await seen(GROUP, since), { replies: [], typing: [] }, "what a group message the bot doesn't answer got");
  }
  // P0: a fast turn: the reply only, no "still working" line, and no typing after the reply. (Whether a fast turn
  // gets one typing indicator depends on how long it takes on this machine; P1 checks the first waits 1 s.)
  {
    const conv = dm("p0");
    const since = await post("P0", activity(conv, "personal", "P0 hello"));
    const { reply, replies, typing } = await untilReply("P0", conv, since, "CHAT-REPLY-OK", { extra: 6_000 });
    same("P0", replies.map((entry) => entry.text.startsWith("CHAT-REPLY-OK")), [true], "a fast turn's replies");
    const late = typing.filter((entry) => entry.at > reply.at);
    if (late.length) F("P0", `typing after a fast turn's reply: ${JSON.stringify(late)} (reply at ${reply.at})`);
  }
  // P1 and P3: a slow 1:1 turn (24 s: past twice the threshold), with its first typing send failing.
  {
    const conv = dm("p1");
    await fetch(`${STUB}/_test/fail-typing`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ count: 1 }) });
    const since = await post("P1", activity(conv, "personal", "LEARN-VERYSLOW P1"));
    const { reply, replies, typing } = await untilReply("P1", conv, since, "CHAT-REPLY-OK");
    // P1: typing from about 1 s, every few seconds, none after the reply.
    if (typing.length < 5) F("P1", `typing sends during a 24 s turn: ${JSON.stringify(typing)}`);
    if (typing[0].at - since < 800) F("P1", `the first typing came ${typing[0].at - since} ms after the message (it waits 1 s)`);
    same("P1", typing[0].accepted, false, "the first typing send (failed on purpose)");
    // A failed typing send isn't retried: the next one is the next interval's (4 s), not a retry.
    if (typing[1].at - typing[0].at < 3_000) F("P1", `a typing send ${typing[1].at - typing[0].at} ms after the failed one: retried`);
    for (let i = 1; i < typing.length; i++) if (typing[i].at - typing[i - 1].at < 3_000) F("P1", `two typing sends ${typing[i].at - typing[i - 1].at} ms apart`);
    const late = typing.filter((entry) => entry.at > reply.at);
    if (late.length) F("P1", `typing after the reply: ${JSON.stringify(late)} (reply at ${reply.at})`);
    // P3: one "still working" line, at the configured 11 s (not the 30 s default, not earlier), before the reply, and
    // only one in a turn past twice the threshold.
    const lines = replies.filter((entry) => entry.text === STILL);
    same("P3", lines.length, 1, `"still working" lines in a 24 s turn (${JSON.stringify(replies)})`);
    if (lines[0].at - since < 10_500) F("P3", `the line came ${lines[0].at - since} ms after the message (threshold 11 s)`);
    if (lines[0].at > reply.at) F("P3", "the line came after the reply");
    same("P3", replies.map((entry) => entry.text === STILL ? "still" : entry.text.startsWith("CHAT-REPLY-OK") ? "reply" : entry.text), ["still", "reply"], "what the 1:1 chat got, in order");
  }
  // P2: a turn that fails after 3 s: typing stops, no line, no reply.
  {
    const conv = dm("p2");
    const since = await post("P2", activity(conv, "personal", "LEARN-SLOWFAIL P2"));
    await sleep(14_000);
    const { replies, typing } = await seen(conv, since);
    if (typing.length < 1) F("P2", "no typing while the failing turn ran");
    const late = typing.filter((entry) => entry.at - since > 8_000);
    if (late.length) F("P2", `typing after the turn failed: ${JSON.stringify(late.map((entry) => entry.at - since))} ms after the message`);
    same("P2", replies.filter((entry) => entry.text === STILL).length, 0, '"still working" lines for a turn that failed after 3 s');
  }
  // P6: a channel turn (mentioned, 13 s): no typing, the line once, then the reply.
  {
    const since = await post("P6", activity(CHANNEL, "channel", "<at>MindStone</at> LEARN-SLOWREPLY P6", { ...mention, channelData: { tenant: { id: TENANT }, channel: { id: CHANNEL } } }));
    const { replies, typing } = await untilReply("P6", CHANNEL, since, "CHAT-REPLY-OK");
    same("P6", typing.length, 0, "typing in a channel");
    same("P6", replies.filter((entry) => entry.text === STILL).length, 1, '"still working" lines in a channel');
  }
  // P8: a group chat turn the bot answers (mentioned, 13 s): typing as in a 1:1 chat, and the line once.
  {
    const since = await post("P8", activity(GROUP, "groupChat", "<at>MindStone</at> LEARN-SLOWREPLY P8", mention));
    const { reply, replies, typing } = await untilReply("P8", GROUP, since, "CHAT-REPLY-OK");
    if (typing.length < 2) F("P8", `typing in a group chat turn the bot answers: ${JSON.stringify(typing)}`);
    if (typing.some((entry) => entry.at > reply.at)) F("P8", "typing after the reply in a group chat");
    same("P8", replies.filter((entry) => entry.text === STILL).length, 1, '"still working" lines in a group chat');
  }
  // P3b: the first send at the threshold fails (one 503): the line is one attempt, never retried after the reply.
  {
    const conv = dm("p3b");
    const since = await post("P3b", activity(conv, "personal", "LEARN-SLOWREPLY P3b"));
    await sleep(Math.max(0, since + 10_300 - Date.now()));
    await fetch(`${STUB}/_test/fail`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ count: 1 }) });
    const { reply, replies } = await untilReply("P3b", conv, since, "CHAT-REPLY-OK", { extra: 12_000 });
    same("P3b", replies.at(-1)?.text, reply.text, `the last message after a failed line send (${JSON.stringify(replies)})`);
    same("P3b", replies.filter((entry) => entry.text === STILL).length, 0, '"still working" lines after its one send failed');
    // The 503 was spent on the line (it was tried, once, and failed), not on nothing.
    if (!/the "still working" line wasn't sent \(Teams send failed: HTTP 503\)/.test(readFileSync(join(process.env.LOG_DIR, "gateway.log"), "utf8"))) F("P3b", "the gateway log doesn't show the line's one send failing with the 503");
  }
  // P9: every typing send takes 4.5 s (longer than the 4 s between them, so one is always on its way): the end of the
  // turn waits for them all, so none is answered after the reply.
  {
    const conv = dm("p9");
    await fetch(`${STUB}/_test/hold-typing`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ ms: 4_500 }) });
    try {
      const since = await post("P9", activity(conv, "personal", "LEARN-SLOWREPLY P9"));
      const { reply, typing } = await untilReply("P9", conv, since, "CHAT-REPLY-OK", { extra: 6_000 });
      if (typing.length < 2) F("P9", `typing sends answered: ${JSON.stringify(typing)}`);
      const late = typing.filter((entry) => entry.at > reply.at);
      if (late.length) F("P9", `typing answered after the reply: ${JSON.stringify(late)} (reply at ${reply.at})`);
    } finally {
      await fetch(`${STUB}/_test/hold-typing`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ ms: 0 }) });
    }
  }
  // PT: typing is held to a reply's checks: a known conversation, its tenant, an allowlisted serviceUrl. Called on
  // the connector directly, with the config narrowed after the conversation was cached.
  {
    const { TEAMS_CONNECTOR } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/connectors/teams.js`);
    const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
    const ctx = { config, channelConfig: config.channels.teams, credential: process.env.TEAMS_SMOKE_APP_PASSWORD };
    const conv = dm("p0");
    const count = async () => (await typingList()).filter((entry) => entry.conversationId === conv).length;
    const before = await count();
    await TEAMS_CONNECTOR.sendTyping(ctx, { chatId: conv });
    same("PT", await count(), before + 1, "typing with the config as it is");
    const refused = async (label, context, chatId, pattern) => {
      try {
        await TEAMS_CONNECTOR.sendTyping(context, { chatId });
        F("PT", `${label}: typing was sent`);
      } catch (error) {
        if (!pattern.test(String(error?.message))) F("PT", `${label}: ${error?.message}`);
      }
    };
    await refused("a narrowed serviceUrl allowlist", { ...ctx, channelConfig: { ...config.channels.teams, allowedServiceUrls: ["http://127.0.0.1:1/elsewhere/"] } }, conv, /serviceUrl is not allowlisted/);
    process.env.TEAMS_SMOKE_OTHER_TENANT_ID = "bbbbbbbb-0000-0000-0000-000000000000";
    await refused("another tenant", { ...ctx, channelConfig: { ...config.channels.teams, tenantIdEnv: "TEAMS_SMOKE_OTHER_TENANT_ID" } }, conv, /another tenant/);
    await refused("a conversation never heard from", ctx, "a:never-heard-from", /no conversation reference/);
    same("PT", await count(), before + 1, "typing sends after the refusals");
  }
  console.log("main ok");
} else if (PHASE === "approval") {
  // P5: replies held for approval. The line is sent (allowlisted), audited by id and conversation, never text; the
  // reply is held; typing stops once the turn ends.
  const conv = dm("p5");
  const auditsBefore = auditLines().length;
  const since = await post("P5", activity(conv, "personal", "LEARN-SLOWREPLY P5"));
  await sleep(24_000);
  const { replies, typing } = await seen(conv, since);
  same("P5", replies.map((entry) => entry.text), [STILL], "what the 1:1 chat got while replies are held for approval");
  if (typing.length < 2) F("P5", `typing while the held turn ran: ${JSON.stringify(typing)}`);
  const late = typing.filter((entry) => entry.at - since > 16_000);
  if (late.length) F("P5", `typing after the held turn ended: ${JSON.stringify(late.map((entry) => entry.at - since))} ms after the message`);
  const unreviewed = auditLines().slice(auditsBefore).filter((line) => line.action === "connector_notice_unreviewed");
  same("P5", unreviewed.map((line) => [line.notice, line.conversation, Object.values(line).some((value) => value === STILL)]), [["teams_still_working", conv, false]], "the unreviewed-send audit lines (id and conversation, never the text)");
  same("P5", [gw.unreviewedNoticeAllowed("teams_still_working", STILL), gw.unreviewedNoticeAllowed("teams_still_working", "Still working on your message. (CHAT-REPLY-OK)"), gw.unreviewedNoticeAllowed("teams_still_working", gw.TEAMS_LINKED_REVIEWED_TEXT)], [true, false, false], "what may go out without review under that id");
  // P5b: the audit file can't be written: no audit line, no unreviewed send. The line isn't sent, and the log says why.
  {
    const conv = dm("p5b");
    const auditFile = join(DATA, "admin", "audit.jsonl");
    const auditsBefore = auditLines().length;
    chmodSync(auditFile, 0o400);
    try {
      const since = await post("P5b", activity(conv, "personal", "LEARN-SLOWREPLY P5b"));
      await sleep(16_000);
      const { replies } = await seen(conv, since);
      same("P5b", replies.filter((entry) => entry.text === STILL).length, 0, '"still working" lines with the audit file unwritable');
    } finally {
      chmodSync(auditFile, 0o600);
    }
    same("P5b", auditLines().slice(auditsBefore).filter((line) => line.action === "connector_notice_unreviewed").length, 0, "unreviewed-send audit lines with the audit file unwritable");
    if (!/an unreviewed notice was not sent: its audit line couldn't be written/.test(readFileSync(join(process.env.LOG_DIR, "gateway.log"), "utf8"))) F("P5b", "the gateway log doesn't say the line wasn't sent for want of its audit line");
  }
  console.log("approval ok");
} else {
  F("phase", `unknown phase ${PHASE}`);
}
