// Checks for smoke-setup-incomplete-connectors.sh (#561): a message to each connector on an install with no model or
// routing set up is answered in the conversation: the owner gets the Admin's line, anyone else the User's. Never silence,
// never a provider error. Each connector is checked against its own local stub, through the same path a live message takes.
// Every check carries a tag (C_<CONNECTOR>); a failure prints `FAIL[tag]: ...` and the run ends with `CHECKS_DONE ...`.
const ADMIN = "MindStone isn't set up yet. Open MindStone settings in the Console and choose Set up MindStone to finish.";
const USER = "MindStone isn't set up yet. Ask your Admin to finish setup.";
const env = process.env;
let count = 0;
const failures = [];
function check(tag, ok, detail) {
  count += 1;
  if (!ok) {
    failures.push(tag);
    console.log(`FAIL[${tag}]: ${detail}`);
  }
}
const short = (value) => JSON.stringify(value)?.slice(0, 400);
const json = async (url, init) => (await fetch(url, init)).json();
const post = (url, body) => json(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Polls a stub until `pick` finds the reply for a conversation (or the budget ends). Returns the text, or undefined. */
async function replyFor(listUrl, listKey, pick, budgetMs = Number(env.SETUP_REPLY_BUDGET_MS ?? 20_000)) {
  const deadline = Date.now() + budgetMs;
  while (Date.now() < deadline) {
    const sent = (await json(listUrl))[listKey] ?? [];
    const found = sent.find(pick);
    if (found) return found;
    await sleep(250);
  }
  return undefined;
}

function expectBoth(tag, name, ownerText, userText) {
  console.log(`OBSERVED connector/${name}: owner=${short(ownerText)} user=${short(userText)}`);
  check(tag, ownerText === ADMIN, `${name}: the owner's message was answered ${short(ownerText)}, expected the Admin's line`);
  check(tag, userText === USER, `${name}: another sender's message was answered ${short(userText)}, expected the User's line`);
}

// --- Telegram
{
  const stub = `http://127.0.0.1:${env.STUB_TELEGRAM_PORT}`;
  await post(`${stub}/_test/push`, { message: { message_id: 1, from: { id: 777 }, chat: { id: 777, type: "private" }, text: "hello owner" } });
  await post(`${stub}/_test/push`, { message: { message_id: 2, from: { id: 888 }, chat: { id: 888, type: "private" }, text: "hello user" } });
  const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.chat_id === 777);
  const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.chat_id === 888);
  expectBoth("C_TELEGRAM", "telegram", owner?.text, user?.text);
}
// --- Slack
{
  const stub = `http://127.0.0.1:${env.STUB_SLACK_PORT}`;
  await post(`${stub}/_test/push`, { event: { type: "message", channel_type: "im", user: "U777", text: "hello owner", ts: "300.100", channel: "D0OWNER" } });
  await post(`${stub}/_test/push`, { event: { type: "message", channel_type: "im", user: "U888", text: "hello user", ts: "300.200", channel: "D0USER" } });
  const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel === "D0OWNER");
  const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel === "D0USER");
  expectBoth("C_SLACK", "slack", owner?.text, user?.text);
}
// --- Discord
{
  const stub = `http://127.0.0.1:${env.STUB_DISCORD_PORT}`;
  await post(`${stub}/_test/push`, { message: { id: "300", channel_id: "D0OWNER", author: { id: "U777", username: "owner" }, content: "hello owner" } });
  await post(`${stub}/_test/push`, { message: { id: "301", channel_id: "D0USER", author: { id: "U888", username: "user" }, content: "hello user" } });
  const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel_id === "D0OWNER");
  const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel_id === "D0USER");
  expectBoth("C_DISCORD", "discord", owner?.content, user?.content);
}
// --- Microsoft Teams (the stub signs the activity the way the service does)
{
  const stub = `http://127.0.0.1:${env.STUB_TEAMS_PORT}`;
  const activity = (conv, aad, text) => ({
    type: "message", id: `act-${conv}`, timestamp: new Date().toISOString(), serviceUrl: env.TEAMS_SERVICE_URL, channelId: "msteams",
    from: { id: `29:${aad}`, name: "Smoke", aadObjectId: aad },
    recipient: { id: env.TEAMS_BOT_ID, name: "MindStone" },
    conversation: { id: conv, conversationType: "personal", tenantId: env.TEAMS_SMOKE_TENANT_ID },
    channelData: { tenant: { id: env.TEAMS_SMOKE_TENANT_ID } },
    text,
  });
  const target = `${env.GATEWAY_URL}/api/messages`;
  const a = await post(`${stub}/_test/send`, { target, activity: activity("a:dm-owner", env.TEAMS_OWNER_AAD, "hello owner"), jwt: {} });
  const b = await post(`${stub}/_test/send`, { target, activity: activity("a:dm-user", env.TEAMS_USER_AAD, "hello user"), jwt: {} });
  check("C_TEAMS", a.status === 200 && b.status === 200, `teams: the connector refused the activity (${a.status}, ${b.status})`);
  const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.conversationId === "a:dm-owner");
  const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.conversationId === "a:dm-user");
  expectBoth("C_TEAMS", "teams", owner?.body?.text, user?.body?.text);
}
// --- Synapse
{
  const stub = `http://127.0.0.1:${env.STUB_SYNAPSE_PORT}`;
  await post(`${stub}/_test/push`, { channel: "owner-private", sender_handle: "owner", body: "hello owner" });
  await post(`${stub}/_test/push`, { channel: "general", sender_handle: "alice", body: "hello user" });
  const owner = await replyFor(`${stub}/_test/posted`, "posted", (m) => m.request?.channel === "owner-private");
  const user = await replyFor(`${stub}/_test/posted`, "posted", (m) => m.request?.channel === "general");
  expectBoth("C_SYNAPSE", "synapse", owner?.request?.body, user?.request?.body);
}
// --- Email (replies go out on the auto send policy here; on the default one the line waits as a draft for an approval).
// The stub sends no Authentication-Results header, so no sender is a verified owner (#61): both get the User's line,
// which is also the check that a sender who can't be verified is never shown where setup is.
{
  const stub = `http://127.0.0.1:${env.STUB_GMAIL_PORT}`;
  await post(`${stub}/_test/push`, { from: "Owner <owner@example.com>", subject: "Owner question", body: "hello owner" });
  await post(`${stub}/_test/push`, { from: "Other <other@example.com>", subject: "Other question", body: "hello user" });
  const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => /To: owner@example\.com/.test(m.decoded ?? ""));
  const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => /To: other@example\.com/.test(m.decoded ?? ""));
  const bodyOf = (m) => (m?.decoded ?? "").split(/\r?\n\r?\n/).slice(1).join("\n\n").trim();
  console.log(`OBSERVED connector/email: unverified-owner=${short(bodyOf(owner))} user=${short(bodyOf(user))}`);
  check("C_EMAIL", bodyOf(owner) === USER, `email: an unverified sender was answered ${short(bodyOf(owner))}, expected the User's line`);
  check("C_EMAIL", bodyOf(user) === USER, `email: another sender was answered ${short(bodyOf(user))}, expected the User's line`);
}

console.log(`CHECKS_DONE phase=connectors count=${count} failed=${failures.length}`);
process.exit(failures.length > 0 ? 1 : 0);
