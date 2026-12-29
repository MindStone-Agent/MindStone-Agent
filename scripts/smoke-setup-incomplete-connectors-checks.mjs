// Checks for smoke-setup-incomplete-connectors.sh (#561): a message to each connector on an install with no model or
// routing set up is answered in the conversation: the owner gets the Admin's line, anyone else the User's. Never silence,
// never a provider error. Each connector is checked against its own local stub, through the same path a live message takes.
// A sender outside a connector's allowlist gets nothing at all (no reply, no event, no draft): the setup line is only for senders the
// connector's access policy admits, so it never confirms the bot exists or tells a stranger the install's state (C_<CONNECTOR>_DENIED).
// Every check carries a tag (C_<CONNECTOR>); a failure prints `FAIL[tag]: ...` and the run ends with `CHECKS_DONE ...`.
const ADMIN = "MindStone isn't set up yet. Open MindStone settings in the Console and choose Set up MindStone.";
const USER = "This agent isn't set up yet. Ask your Admin to finish setup in the Console.";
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

/** A sender the access policy rejects gets nothing: no reply in the stub, after the admitted messages around it were all answered. */
async function denied(tag, name, listUrl, listKey, pick) {
  await sleep(1500);
  const sent = (await json(listUrl))[listKey] ?? [];
  const found = sent.filter(pick);
  console.log(`OBSERVED connector/${name}: non-allowlisted sender got ${found.length} repl${found.length === 1 ? "y" : "ies"}`);
  check(tag, found.length === 0, `${name}: a sender outside the allowlist was answered: ${short(found)}`);
}

function expectBoth(tag, name, ownerText, userText) {
  console.log(`OBSERVED connector/${name}: owner=${short(ownerText)} user=${short(userText)}`);
  check(tag, ownerText === ADMIN, `${name}: the owner's message was answered ${short(ownerText)}, expected the Admin's line`);
  check(tag, userText === USER, `${name}: another sender's message was answered ${short(userText)}, expected the User's line`);
}

if (env.PHASE === "email-approval") {
  // Email on the DEFAULT send policy (approval_required): a reply is a draft in Approvals, never a send. The stub passes an
  // Authentication-Results header, so one sender is a verified owner. A new set of addresses keeps the first phase's mail out of this one.
  const stub = `http://127.0.0.1:${env.STUB_GMAIL_PORT}`;
  const sentBefore = ((await json(`${stub}/_test/sent`)).sent ?? []).length;
  const auth = [{ name: "Authentication-Results", value: "mx.google.com; dkim=pass header.d=example.com; dmarc=pass header.from=example.com" }];
  await post(`${stub}/_test/push`, { from: "Stranger <stranger2@elsewhere.example>", subject: "Let me in", body: "let me in" });
  await post(`${stub}/_test/push`, { from: "Owner <owner2@example.com>", subject: "Owner question", body: "hello owner", headers: auth });
  await post(`${stub}/_test/push`, { from: "Other <other2@example.com>", subject: "Other question", body: "hello user" });
  const { readFileSync, existsSync, readdirSync } = await import("node:fs");
  const file = `${env.DATA_DIR}/approvals/actions.json`;
  const drafts = () => (existsSync(file) ? JSON.parse(readFileSync(file, "utf8")).actions ?? [] : []).filter((a) => a.kind === "connector_send" && a.connectorId === "email");
  for (let i = 0; i < 80 && drafts().length < 2; i += 1) await sleep(250);
  await sleep(1500);
  const d = drafts();
  console.log(`OBSERVED connector/email (approval_required): ${short(d.map((a) => a.send?.text))}`);
  check("C_EMAIL_DRAFTS", d.length === 2, `email: ${d.length} drafts, expected 2 (the verified owner and the other admitted sender; none for the rejected sender)`);
  check("C_EMAIL_ADMIN", d.filter((a) => a.send?.text === ADMIN).length === 1, "email: the verified owner's draft is not the Admin's line");
  check("C_EMAIL_DRAFTS", d.filter((a) => a.send?.text === USER).length === 1, "email: the other sender's draft is not the User's line");
  // A rejected sender leaves nothing: no draft (above), no transcript line, and nothing was sent without approval.
  const dir = `${env.DATA_DIR}/transcripts`;
  const lines = existsSync(dir) ? readdirSync(dir).filter((n) => n.endsWith(".jsonl")).flatMap((n) => readFileSync(`${dir}/${n}`, "utf8").split("\n").filter(Boolean)) : [];
  check("C_EMAIL_DRAFTS", !lines.some((l) => /stranger2@elsewhere/.test(l)) && ((await json(`${stub}/_test/sent`)).sent ?? []).length === sentBefore, "email: the rejected sender left a transcript line, or a reply was sent without approval");
} else {
  // --- Telegram
  {
    const stub = `http://127.0.0.1:${env.STUB_TELEGRAM_PORT}`;
    await post(`${stub}/_test/push`, { message: { message_id: 9, from: { id: 666 }, chat: { id: 666, type: "private" }, text: "let me in" } });
    await post(`${stub}/_test/push`, { message: { message_id: 1, from: { id: 777 }, chat: { id: 777, type: "private" }, text: "hello owner" } });
    await post(`${stub}/_test/push`, { message: { message_id: 2, from: { id: 888 }, chat: { id: 888, type: "private" }, text: "hello user" } });
    const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.chat_id === 777);
    const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.chat_id === 888);
    expectBoth("C_TELEGRAM", "telegram", owner?.text, user?.text);
    await denied("C_TELEGRAM_DENIED", "telegram", `${stub}/_test/sent`, "sent", (m) => m.chat_id === 666);
  }
  // --- Slack
  {
    const stub = `http://127.0.0.1:${env.STUB_SLACK_PORT}`;
    await post(`${stub}/_test/push`, { event: { type: "message", channel_type: "im", user: "U666", text: "let me in", ts: "300.050", channel: "D0DENIED" } });
    await post(`${stub}/_test/push`, { event: { type: "message", channel_type: "im", user: "U777", text: "hello owner", ts: "300.100", channel: "D0OWNER" } });
    await post(`${stub}/_test/push`, { event: { type: "message", channel_type: "im", user: "U888", text: "hello user", ts: "300.200", channel: "D0USER" } });
    const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel === "D0OWNER");
    const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel === "D0USER");
    expectBoth("C_SLACK", "slack", owner?.text, user?.text);
    await denied("C_SLACK_DENIED", "slack", `${stub}/_test/sent`, "sent", (m) => m.channel === "D0DENIED");
  }
  // --- Discord
  {
    const stub = `http://127.0.0.1:${env.STUB_DISCORD_PORT}`;
    await post(`${stub}/_test/push`, { message: { id: "299", channel_id: "D0DENIED", author: { id: "U666", username: "stranger" }, content: "let me in" } });
    await post(`${stub}/_test/push`, { message: { id: "300", channel_id: "D0OWNER", author: { id: "U777", username: "owner" }, content: "hello owner" } });
    await post(`${stub}/_test/push`, { message: { id: "301", channel_id: "D0USER", author: { id: "U888", username: "user" }, content: "hello user" } });
    const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel_id === "D0OWNER");
    const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.channel_id === "D0USER");
    expectBoth("C_DISCORD", "discord", owner?.content, user?.content);
    await denied("C_DISCORD_DENIED", "discord", `${stub}/_test/sent`, "sent", (m) => m.channel_id === "D0DENIED");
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
    await post(`${stub}/_test/send`, { target, activity: activity("a:dm-denied", env.TEAMS_STRANGER_AAD, "let me in"), jwt: {} });
    const a = await post(`${stub}/_test/send`, { target, activity: activity("a:dm-owner", env.TEAMS_OWNER_AAD, "hello owner"), jwt: {} });
    const b = await post(`${stub}/_test/send`, { target, activity: activity("a:dm-user", env.TEAMS_USER_AAD, "hello user"), jwt: {} });
    check("C_TEAMS", a.status === 200 && b.status === 200, `teams: the connector refused the activity (${a.status}, ${b.status})`);
    const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.conversationId === "a:dm-owner");
    const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => m.conversationId === "a:dm-user");
    expectBoth("C_TEAMS", "teams", owner?.body?.text, user?.body?.text);
    await denied("C_TEAMS_DENIED", "teams", `${stub}/_test/sent`, "sent", (m) => m.conversationId === "a:dm-denied");
  }
  // --- Synapse
  {
    const stub = `http://127.0.0.1:${env.STUB_SYNAPSE_PORT}`;
    const mallory = await post(`${stub}/_test/push`, { channel: "general", sender_handle: "mallory", body: "let me in" });
    await post(`${stub}/_test/push`, { channel: "owner-private", sender_handle: "owner", body: "hello owner" });
    await post(`${stub}/_test/push`, { channel: "general", sender_handle: "alice", body: "hello user" });
    const owner = await replyFor(`${stub}/_test/posted`, "posted", (m) => m.request?.channel === "owner-private");
    const user = await replyFor(`${stub}/_test/posted`, "posted", (m) => m.request?.channel === "general");
    // The owner's message in an owner channel is read by the channel's other members: it gets the User line, which never says where setup is.
    console.log(`OBSERVED connector/synapse: owner-channel=${short(owner?.request?.body)} user=${short(user?.request?.body)}`);
    check("C_SYNAPSE", owner?.request?.body === USER, `synapse: the owner in an owner channel was answered ${short(owner?.request?.body)}, expected the User's line`);
    check("C_SYNAPSE", user?.request?.body === USER, `synapse: another sender was answered ${short(user?.request?.body)}, expected the User's line`);
    await denied("C_SYNAPSE_DENIED", "synapse", `${stub}/_test/posted`, "posted", (m) => m.reply_to === mallory.id);
  }
  // --- Email (replies go out on the auto send policy here; on the default one the line waits as a draft for an approval).
  // The stub sends no Authentication-Results header, so no sender is a verified owner (#61): both get the User's line,
  // which is also the check that a sender who can't be verified is never shown where setup is.
  {
    const stub = `http://127.0.0.1:${env.STUB_GMAIL_PORT}`;
    await post(`${stub}/_test/push`, { from: "Stranger <stranger@elsewhere.example>", subject: "Let me in", body: "let me in" });
    await post(`${stub}/_test/push`, { from: "Owner <owner@example.com>", subject: "Owner question", body: "hello owner" });
    await post(`${stub}/_test/push`, { from: "Other <other@example.com>", subject: "Other question", body: "hello user" });
    const owner = await replyFor(`${stub}/_test/sent`, "sent", (m) => /To: owner@example\.com/.test(m.decoded ?? ""));
    const user = await replyFor(`${stub}/_test/sent`, "sent", (m) => /To: other@example\.com/.test(m.decoded ?? ""));
    const bodyOf = (m) => (m?.decoded ?? "").split(/\r?\n\r?\n/).slice(1).join("\n\n").trim();
    console.log(`OBSERVED connector/email: unverified-owner=${short(bodyOf(owner))} user=${short(bodyOf(user))}`);
    check("C_EMAIL", bodyOf(owner) === USER, `email: an unverified sender was answered ${short(bodyOf(owner))}, expected the User's line`);
    await denied("C_EMAIL_DENIED", "email", `${stub}/_test/sent`, "sent", (m) => /To: stranger@elsewhere\.example/.test(m.decoded ?? ""));
    check("C_EMAIL", bodyOf(user) === USER, `email: another sender was answered ${short(bodyOf(user))}, expected the User's line`);
  }

  // One setup_incomplete event per admitted message (6 connectors x 2), none for a sender the policy rejected, and none visible to them.
  {
    const { readdirSync, readFileSync, existsSync } = await import("node:fs");
    const dir = `${env.DATA_DIR}/transcripts`;
    const events = existsSync(dir) ? readdirSync(dir).filter((n) => n.endsWith(".jsonl")).flatMap((n) => readFileSync(`${dir}/${n}`, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l))) : [];
    const setup = events.filter((e) => e.role === "event" && e.metadata?.event === "setup_incomplete" && e.metadata?.source === "connector");
    const by = (id) => setup.filter((e) => e.metadata?.connector === id).length;
    console.log(`OBSERVED connector events: ${short(Object.fromEntries(["telegram", "slack", "discord", "teams", "synapse", "email"].map((id) => [id, by(id)])))}`);
    for (const id of ["telegram", "slack", "discord", "teams", "synapse", "email"]) check("C_EVENTS", by(id) === 2, `${id}: ${by(id)} setup_incomplete events, expected 2 (one per admitted message, none for the rejected sender)`);
  }

}

console.log(`CHECKS_DONE phase=${env.PHASE === "email-approval" ? "email-approval" : "connectors"} count=${count} failed=${failures.length}`);
process.exit(failures.length > 0 ? 1 : 0);
